//! Generated executor walks compared across core, direct and lockstep.
const std = @import("std");
const kosmos = @import("kosmos");
const horos = @import("horos");
const evaluator = @import("protean_launch");
const law_options = @import("law_options");

const protocol = horos.data.invocation;
const Origin = evaluator.Origin;

const forms = [_]kosmos.Realization{ .core, .direct, .lockstep };
const walk_ops_max = 12;
const exhaustive_ops = 3;
const finish_steps_max: usize = 1 << 16;
const small_pace: u64 = 512;
const large_pace: u64 = evaluator.root_base_quantum;
const quanta = [_]u64{ 0, 1, 256 };
const fault_indices = 4;
const failures_reported = 16;

const yielding_image = blk: {
    @setEvalBranchQuota(10_000);
    var image: [52]u8 = undefined;
    _ = std.fmt.hexToBytes(
        &image,
        "41424c5f4250493303000000200000000000000001000001020a00000001000001000100" ++
            "00020000070100000000000000000000",
    ) catch unreachable;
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
    restore: Origin,
    begin: Request,
    step: Fault,
    complete: struct { request: Request, fault: Fault },
    retain,
    runtime,
    realize: struct { runtime: Runtime, decision: Decision },
    awaiting,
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
            .start, .restore => |origin| std.debug.print("{s}({s})", .{
                @tagName(self),
                @tagName(origin),
            }),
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
    for ([_]Origin{ .program, .selected }) |origin| ops = ops ++ [_]Op{.{ .restore = origin }};
    for (representative_requests) |request| ops = ops ++ [_]Op{.{ .begin = request }};
    for (faults) |fault| ops = ops ++ [_]Op{.{ .step = fault }};
    for (representative_requests) |request| {
        ops = ops ++ [_]Op{.{ .complete = .{ .request = request, .fault = .none } }};
    }
    for ([_]Fault{ .{ .output = 0 }, .{ .output = 1 }, .{ .root = 0 }, .{ .root = 1 } }) |fault| {
        ops = ops ++ [_]Op{.{ .complete = .{ .request = representative_requests[2], .fault = fault } }};
    }
    ops = ops ++ [_]Op{ .retain, .runtime };
    for (std.enums.values(Runtime)) |runtime| for (std.enums.values(Decision)) |decision| {
        ops = ops ++ [_]Op{.{ .realize = .{ .runtime = runtime, .decision = decision } }};
    };
    ops = ops ++ [_]Op{ .awaiting, .retire };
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
        .{ .restore = .program },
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

    fn note(self: *Transcript, a: std.mem.Allocator, op: usize, label: []const u8, value: []const u8) !void {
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

const Mode = enum { plain, retry, stripped, finish };

const Capsule = struct { bytes: []const u8, pending: evaluator.Pending, runtime: Runtime };
const TurnState = union(enum) { none, some: ControlKind, unknown };
const Terminal = struct { outcome: [32]u8, checkpoint: [32]u8 };

const Lane = struct {
    launched: evaluator.Launched,
    packaged: kosmos.RuntimeArtifact,

    fn close(self: *Lane) void {
        self.packaged.deinit();
        self.launched.close() catch |err| {
            std.debug.panic("walk roots close failed: {s}", .{@errorName(err)});
        };
    }
};

const Env = struct {
    a: std.mem.Allocator,
    lanes: [forms.len]Lane,
    foreign: kosmos.RuntimeArtifact,

    fn init(a: std.mem.Allocator) !Env {
        var env: Env = undefined;
        env.a = a;
        var opened: usize = 0;
        errdefer for (env.lanes[0..opened]) |*lane| lane.close();
        for (forms, &env.lanes) |selected, *lane| {
            lane.launched = try evaluator.launch(a, &yielding_image, selected);
            lane.packaged = lane.launched.roots.retainRuntime() catch |err| {
                lane.launched.close() catch {};
                return err;
            };
            opened += 1;
        }
        const compiled = try kosmos.RuntimeCompiler.compile(a, .{
            .horos_package = env.lanes[0].packaged.content.value.manifest.compiler.horos_package,
            .hooks = .{ .control = false, .storage = true },
        });
        defer a.free(compiled);
        env.foreign = try kosmos.RuntimeArtifact.init(
            a,
            compiled,
            kosmos.RuntimeCapsule.reference(compiled).digest,
        );
        return env;
    }
    fn deinit(self: *Env) void {
        self.foreign.deinit();
        for (&self.lanes) |*lane| lane.close();
    }
    fn artifact(self: *Env, lane: *Lane, runtime: Runtime) *const kosmos.RuntimeArtifact {
        return switch (runtime) {
            .packaged => &lane.packaged,
            .foreign => &self.foreign,
        };
    }
};

const provenance: kosmos.RuntimeCapsule.Provenance = .{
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
    ) kosmos.RuntimeCapsule.SwitchDecision {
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
    _: kosmos.RuntimeCapsule.Reference,
    _: kosmos.RuntimeCapsule.Record,
    _: kosmos.RuntimeCapsule.Reference,
) anyerror!void {}

const Run = struct {
    env: *Env,
    lane: *Lane,
    a: std.mem.Allocator,
    mode: Mode,
    pace: u64,
    transcript: *Transcript,
    heap: RootHeap,
    root: ?*evaluator.Root = null,
    created: Origin = .program,
    origin: Origin = .program,
    runtime: Runtime = .packaged,
    held: TurnState = .none,
    terminal: ?Terminal = null,
    capsules: std.ArrayList(Capsule) = .empty,

    fn walk(self: *Run, ops: []const Op) !void {
        for (ops, 0..) |op, index| try self.apply(index, op);
        try self.dispose(ops.len);
    }

    fn apply(self: *Run, index: usize, op: Op) !void {
        switch (op) {
            .start => |origin| try self.start(index, origin),
            .restore => |origin| try self.restore(index, origin),
            else => {
                const root = self.root orelse return self.transcript.text(self.a, index, "no root");
                try self.rooted(index, op, root);
            },
        }
    }

    fn rooted(self: *Run, index: usize, op: Op, root: *evaluator.Root) !void {
        const t = self.transcript;
        switch (op) {
            .start, .restore => unreachable,
            .begin => |request| {
                const begun = root.begin(request.value());
                try self.noteDone(index, begun);
                if (begun) |_| self.held = .{ .some = request.control } else |_| {}
                try t.text(self.a, index, if (self.heap.freed) "turned released" else "turned kept");
            },
            .step => |fault| try self.turn(index, root, null, fault),
            .complete => |value| try self.turn(index, root, value.request, value.fault),
            .retain => {
                self.heap.watch(null);
                const retained = root.retainTurn(provenance);
                const suspension = retained catch |err| return t.text(self.a, index, @errorName(err));
                const awaiting = root.awaitingPublication();
                try self.capsules.append(self.a, .{
                    .bytes = try self.a.dupe(u8, suspension.capsule),
                    .pending = .{
                        .control = try ownedControl(self.a, suspension.control),
                        .quantum = suspension.quantum,
                        .cut_ready = awaiting,
                    },
                    .runtime = self.runtime,
                });
                var hash = std.crypto.hash.sha2.Sha256.init(.{});
                hashControl(&hash, suspension.control);
                hash.update(std.mem.asBytes(&suspension.quantum));
                hash.update(&.{@intFromBool(awaiting)});
                const cut = hash.finalResult();
                var value: [64]u8 = undefined;
                value[0..32].* = cut;
                value[32..64].* = digest(suspension.capsule);
                try t.noteCut(self.a, index, "retained", &value, &cut);
            },
            .runtime => {
                const bytes = root.runtimeBytes(self.a) catch |err|
                    return t.text(self.a, index, @errorName(err));
                try t.note(self.a, index, "runtime", bytes);
            },
            .realize => |value| {
                self.heap.watch(null);
                var publication: Publication = .{ .decision = value.decision };
                const decided = root.realize(self.env.artifact(self.lane, value.runtime), provenance, .{
                    .context = &publication,
                    .publish = Publication.publish,
                });
                const decision = decided catch |err| return t.text(self.a, index, @errorName(err));
                if (decision == .committed) {
                    self.runtime = value.runtime;
                    if (value.runtime == .foreign) self.origin = .selected;
                }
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

    fn turn(self: *Run, index: usize, root: *evaluator.Root, request: ?Request, fault: Fault) !void {
        const t = self.transcript;
        self.heap.watch(null);
        const applied: Fault = switch (self.mode) {
            .plain, .retry => switch (fault) {
                .root => if (self.created == .selected) fault else .none,
                else => fault,
            },
            .stripped, .finish => .none,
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
            self.held = if (applied == .root and payload) .unknown else .{ .some = value.control };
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
                const refused: ?ControlKind = if (request) |turn_request| switch (before) {
                    .none => turn_request.control,
                    else => null,
                } else switch (before) {
                    .some => |control| control,
                    else => null,
                };
                if (refused) |control| self.terminalRefusal(index, root, control, err);
            }
            if (err == error.InvalidState and request == null and before == .none) self.held = .none;
            return t.text(self.a, index, @errorName(err));
        };
        const turned = value orelse {
            if (self.terminal != null and applied == .none)
                self.violate(index, "a terminal root reported a pending turn");
            return t.text(self.a, index, "pending");
        };
        const control: ?ControlKind = switch (self.held) {
            .some => |control| control,
            else => null,
        };
        try self.published(index, control, turned, applied);
    }

    fn completed(
        self: *Run,
        root: *evaluator.Root,
        output: std.mem.Allocator,
        request: Request,
    ) anyerror!?evaluator.Turned {
        if (self.mode != .finish) return try root.complete(output, request.value());
        try root.begin(request.value());
        return try finished(root, output);
    }

    fn stepped(self: *Run, root: *evaluator.Root, output: std.mem.Allocator) anyerror!?evaluator.Turned {
        if (self.mode != .finish) return root.step(output);
        return try finished(root, output);
    }

    fn retried(self: *Run, index: usize, root: *evaluator.Root, request: ?Request) !void {
        const t = self.transcript;
        if (request) |value| {
            root.begin(value.value()) catch |err| switch (err) {
                error.InvalidState => {},
                else => return t.text(self.a, index, @errorName(err)),
            };
            if (self.held == .none) self.held = .{ .some = value.control };
            self.lane.launched.witness.pace(std.math.maxInt(u64));
            defer self.lane.launched.witness.pace(self.pace);
            const turned = finished(root, self.a) catch |err|
                return t.text(self.a, index, @errorName(err));
            return self.published(index, value.control, turned, .none);
        }
        const stepped_once = root.step(self.a) catch |err| return t.text(self.a, index, @errorName(err));
        const turned = stepped_once orelse return t.text(self.a, index, "pending");
        const control: ?ControlKind = switch (self.held) {
            .some => |control| control,
            else => null,
        };
        try self.published(index, control, turned, .none);
    }

    fn published(
        self: *Run,
        index: usize,
        control: ?ControlKind,
        turned: evaluator.Turned,
        applied: Fault,
    ) !void {
        const outcome = digest(turned.outcome);
        const checkpoint = digest(turned.checkpoint);
        if (self.terminal) |terminal| if (applied == .none) {
            if (self.origin == .selected or control != .none)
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
        control: ControlKind,
        err: anyerror,
    ) void {
        if (err != error.InvalidState) {
            self.violate(index, "a terminal root refused a turn with another error");
            return;
        }
        if (self.origin == .program and control == .none)
            self.violate(index, "a published terminal root refused a turn without control");
        if (root.awaitingPublication())
            self.violate(index, "a refused terminal turn left a cut awaiting publication");
    }

    fn violate(self: *Run, index: usize, law: []const u8) void {
        if (self.transcript.violation == null) self.transcript.violation = .{ .op = index, .law = law };
    }

    fn start(self: *Run, index: usize, origin: Origin) !void {
        try self.dispose(index);
        const a = self.heap.allocator();
        const roots = self.lane.launched.roots;
        const instance: protocol.Instance = .{ .initial_args = start_args };
        const started = switch (origin) {
            .program => roots.start(a, @splat(1), instance),
            .selected => roots.startSelected(a, @splat(1), &yielding_image, instance, &self.env.foreign),
        };
        const root = started catch |err| return self.transcript.text(self.a, index, @errorName(err));
        self.adopt(root, origin, if (origin == .program) .packaged else .foreign, .none);
        try self.transcript.text(self.a, index, "started");
    }

    fn restore(self: *Run, index: usize, origin: Origin) !void {
        if (self.capsules.items.len == 0) return self.transcript.text(self.a, index, "no capsule");
        try self.dispose(index);
        const capsule = self.capsules.items[self.capsules.items.len - 1];
        const restored = self.lane.launched.roots.restore(
            self.heap.allocator(),
            @splat(2),
            origin,
            &yielding_image,
            self.env.artifact(self.lane, capsule.runtime),
            capsule.bytes,
            .{ .context = self, .claim = acceptCapsule },
            capsule.pending,
        );
        const foreign = origin == .program and capsule.runtime != .packaged;
        const root = restored catch |err| {
            if (foreign and err != error.ForeignProgram)
                self.violate(index, "a foreign capsule restored as the program failed otherwise");
            return self.transcript.text(self.a, index, @errorName(err));
        };
        if (foreign) self.violate(index, "a foreign capsule was restored as the program");
        self.adopt(root, origin, capsule.runtime, .{ .some = controlKind(capsule.pending.control) });
        try self.transcript.text(self.a, index, "restored");
    }

    fn adopt(self: *Run, root: *evaluator.Root, origin: Origin, runtime: Runtime, held: TurnState) void {
        self.root = root;
        self.created = origin;
        self.origin = origin;
        self.runtime = runtime;
        self.held = held;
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
            if (root.retainTurn(provenance)) |_| {
                try t.text(self.a, index, "retained to retire");
            } else |retained| try t.text(self.a, index, @errorName(retained));
            if (root.retire()) |_| {
                try t.text(self.a, index, "retired");
            } else |again| {
                try t.text(self.a, index, @errorName(again));
                root.close() catch |closed| std.debug.panic(
                    "walk root neither retires nor closes: {s}",
                    .{@errorName(closed)},
                );
                try t.text(self.a, index, "closed");
            }
        }
        root.destroy() catch |err| std.debug.panic("walk root destroy: {s}", .{@errorName(err)});
        self.root = null;
        self.held = .none;
        self.terminal = null;
    }

    fn noteDone(self: *Run, index: usize, done: anyerror!void) !void {
        if (done) |_| try self.transcript.text(self.a, index, "ok") else |err| {
            try self.transcript.text(self.a, index, @errorName(err));
        }
    }
};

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
    var transcript: Transcript = .{};
    var run: Run = .{
        .env = env,
        .lane = lane,
        .a = arena,
        .mode = mode,
        .pace = pace,
        .transcript = &transcript,
        .heap = .{ .parent = env.a },
    };
    try run.walk(ops);
    return transcript;
}

const Divergence = struct {
    law: []const u8,
    form: kosmos.Realization,
    op: usize,
    expected: Entry,
    actual: Entry,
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

fn check(env: *Env, ops: []const Op, pace: u64) !?Divergence {
    var arena_state = std.heap.ArenaAllocator.init(env.a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var plain: [forms.len]Transcript = undefined;
    for (0..forms.len) |form| {
        plain[form] = try transcribe(env, arena, form, ops, .plain, pace);
        if (violated(form, plain[form])) |found| return found;
    }
    for (1..forms.len) |form| {
        if (compare("executor transcripts agree", form, .value, plain[0], plain[form])) |found|
            return found;
    }
    var faulted = false;
    var stepping = false;
    for (ops) |op| {
        faulted = faulted or op.fault() != .none;
        stepping = stepping or op == .step;
    }
    var stripped_ops: [walk_ops_max]Op = undefined;
    for (ops, 0..) |op, index| stripped_ops[index] = op.stripped();
    const stripped = stripped_ops[0..ops.len];
    for (0..forms.len) |form| {
        if (faulted) {
            const retried = try transcribe(env, arena, form, ops, .retry, pace);
            if (violated(form, retried)) |found| return found;
            const clean = try transcribe(env, arena, form, stripped, .stripped, pace);
            if (violated(form, clean)) |found| return found;
            if (compare("a retry reproduces the failure-free transcript", form, .value, clean, retried)) |found|
                return found;
        }
        if (stepping) {
            const small = try transcribe(env, arena, form, stripped, .finish, small_pace);
            if (violated(form, small)) |found| return found;
            const large = try transcribe(env, arena, form, stripped, .finish, large_pace);
            if (violated(form, large)) |found| return found;
            if (compare("cuts do not depend on the base quantum", form, .cut, small, large)) |found|
                return found;
        }
    }
    return null;
}

const Failure = struct {
    source: []const u8,
    seed: u64,
    ops: [walk_ops_max]Op,
    len: usize,
    divergence: Divergence,
};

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
        const first = try check(env, ops, pace) orelse return false;
        self.failures += 1;
        if (!self.distinct(first)) return true;
        var len: usize = 1;
        const divergence = while (len <= ops.len) : (len += 1) {
            if (try check(env, ops[0..len], pace)) |divergence| break divergence;
        } else unreachable;
        std.debug.print("executor walk {s} seed {d} pace {d} fails {s} on {s} at op {d}: expected {s}, got {s}\n  shortest failing prefix:", .{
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

fn randomOp(random: std.Random) Op {
    const weights = [_]u8{ 1, 2, 3, 5, 5, 2, 2, 3, 1, 1 };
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
        1 => .{ .restore = if (random.boolean()) .program else .selected },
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

fn laneSeed() !u64 {
    const launched = try evaluator.launch(std.testing.allocator, &yielding_image, null);
    defer launched.close() catch |err| std.debug.panic("lane roots close: {s}", .{@errorName(err)});
    return @as(u64, @backingInt(launched.witness.realization())) << 32;
}

pub fn agree() !void {
    var heap = std.heap.SafeAllocator.init(std.heap.page_allocator, .{
        .stack_trace_frames = 0,
        .check_write_after_free = false,
    });
    defer if (heap.deinit() != 0) @panic("executor walks leaked");
    var env = try Env.init(heap.allocator());
    defer env.deinit();
    var report: Report = .{};
    const started = now();
    for (pinned, 0..) |ops, index| for ([_]u64{ small_pace, large_pace }) |pace| {
        _ = try report.found(&env, "pinned", index, ops, pace);
    };
    var ops: [walk_ops_max]Op = undefined;
    var enumerated: u64 = 0;
    for (1..exhaustive_ops + 1) |len| for ([_]Origin{ .program, .selected }) |origin| {
        ops[0] = .{ .start = origin };
        try exhaust(&env, &report, &ops, 1, len, &enumerated);
    };
    const exhausted = now();
    const base = try laneSeed();
    for (0..law_options.executor_walks) |index| {
        const seed = base + index;
        const pace = if (seed % 2 == 0) small_pace else large_pace;
        _ = try report.found(&env, "seeded", seed, seededWalk(seed, &ops), pace);
    }
    const seeded = now();
    std.debug.print(
        "executor transcripts: {d} pinned, {d} exhaustive in {d} ms, {d} seeded in {d} ms; {d} failing\n",
        .{
            pinned.len,
            enumerated,
            (exhausted - started) / std.time.ns_per_ms,
            law_options.executor_walks,
            (seeded - exhausted) / std.time.ns_per_ms,
            report.failures,
        },
    );
    if (report.failures != 0) return error.ExecutorTranscriptsDiverged;
}

fn exhaust(
    env: *Env,
    report: *Report,
    ops: *[walk_ops_max]Op,
    filled: usize,
    len: usize,
    enumerated: *u64,
) !void {
    if (filled == len) {
        _ = try report.found(env, "exhaustive", enumerated.*, ops[0..len], small_pace);
        enumerated.* += 1;
        return;
    }
    for (alphabet) |op| {
        ops[filled] = op;
        try exhaust(env, report, ops, filled + 1, len, enumerated);
    }
}

fn now() u64 {
    return @intCast(std.Io.Clock.awake.now(std.testing.io).nanoseconds);
}

test "executor transcripts agree across core direct and lockstep" {
    agree() catch |err| {
        std.debug.print("law failed with error.{s}\n", .{@errorName(err)});
        return err;
    };
}
