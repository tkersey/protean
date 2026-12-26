//! One environmental or pure recovery slot. Its private region and immutable
//! request outlive join; it never holds a Store or a Resident pointer.
const std = @import("std");
const jobs = @import("protean_jobs");
const c = @import("native_c");
const data = @import("horos_data");
const tasks = @import("tasks.zig");
const registry = @import("registry.zig");
const tools = @import("tool_construction.zig");
const kosmos = @import("kosmos");

pub const Mailbox = struct {
    read_fd: c_int,
    write_fd: c_int,

    pub fn init() !Mailbox {
        var fds: [2]c_int = undefined;
        if (c.protean_native_pipe(&fds) != 0) return error.IoUnavailable;
        errdefer {
            _ = c.close(fds[0]);
            _ = c.close(fds[1]);
        }
        for (fds) |fd| {
            const flags = c.fcntl(fd, c.F_GETFL);
            if (flags < 0 or c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK) < 0)
                return error.IoUnavailable;
        }
        return .{ .read_fd = fds[0], .write_fd = fds[1] };
    }

    pub fn deinit(self: *Mailbox) void {
        _ = c.close(self.read_fd);
        _ = c.close(self.write_fd);
        self.* = undefined;
    }

    pub fn signal(self: *const Mailbox) void {
        const byte = [1]u8{1};
        for (0..8) |_| {
            const written = c.write(self.write_fd, &byte, byte.len);
            if (written >= 0 or std.c.errno(written) != .INTR) return;
        }
    }

    pub fn drain(self: *const Mailbox) void {
        var bytes: [64]u8 = undefined;
        while (c.read(self.read_fd, &bytes, bytes.len) > 0) {}
    }

    pub fn wait(self: *const Mailbox, milliseconds: c_int) !void {
        var fds = [_]c.struct_pollfd{.{ .fd = self.read_fd, .events = c.POLLIN, .revents = 0 }};
        const count = c.poll(&fds, fds.len, milliseconds);
        if (count < 0 and std.c.errno(count) != .INTR) return error.IoUnavailable;
    }
};

pub const Worker = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    tools: tools.WorkerTools,
    arena: std.heap.ArenaAllocator = undefined,
    work: tasks.Work = undefined,
    send_gate: *registry.SendGate = undefined,
    send: registry.SendGate.Send = .{},
    plan_probe: jobs.Probe = jobs.no_probe,
    send_probe: if (@import("builtin").is_test) ?*SendProbe else void =
        if (@import("builtin").is_test) null else {},
    authority: registry.Authority = undefined,
    environment: ?*anyopaque = null,
    checks: ?*kosmos.Checks = null,
    mailbox: ?*const Mailbox = null,
    future: ?std.Io.Future(void) = null,
    cancel_future: ?std.Io.Future(void) = null,
    done: std.Io.Event = .unset,
    joined: std.Io.Event = .unset,
    cancellation: std.atomic.Value(bool) = .init(false),
    invoked: bool = false,
    result: ?tasks.WorkResult = null,
    /// Diagnostic detail for an ordinary acquisition classified as unknown or
    /// not sent. The tagged result alone controls durable publication.
    failure: ?anyerror = null,

    pub const SendProbe = struct {
        before: std.Io.Event = .unset,
        proceed: std.Io.Event = .unset,
        held: std.Io.Event = .unset,
    };

    pub fn init(a: std.mem.Allocator, io: std.Io) !*Worker {
        const self = try a.create(Worker);
        errdefer a.destroy(self);
        self.* = .{ .io = io, .allocator = a, .tools = .{ .allocator = a } };
        return self;
    }
    pub fn deinit(self: *Worker, a: std.mem.Allocator) !void {
        if (self.future != null) return error.Busy;
        self.send.retire();
        try self.tools.deinit();
        a.destroy(self);
    }
    pub fn start(
        self: *Worker,
        work: tasks.Work,
        service: anytype,
        mailbox: ?*const Mailbox,
    ) !void {
        if (self.future != null) return error.Busy;
        const owner: *tasks.Service(@TypeOf(service.*).ApplicationTypes) = service;
        const head = try owner.namespace.sealedHead();
        const issued = try owner.attempts.retained(work);
        if (issued.sealed_at == 0 or issued.sealed_at > head.head.generation)
            return error.Unsealed;
        if (issued.started) return error.Busy;
        const checks = try owner.workChecks().retain();
        errdefer checks.release();
        self.arena = .init(self.allocator);
        self.work = issued.*;
        self.send_gate = &owner.namespace.store.send_gate;
        self.authority = owner.profile.authority;
        self.environment = owner.profile.environment;
        self.checks = checks;
        self.mailbox = mailbox;
        self.result = null;
        self.failure = null;
        self.invoked = false;
        self.done.reset();
        self.joined.reset();
        self.cancellation.store(false, .release);
        self.cancel_future = null;
        if (handsOriginal(issued.*)) self.send_gate.authorize(&self.send, issued.attempt);
        self.future = self.io.concurrent(execute, .{self}) catch |err| {
            self.checks = null;
            self.send.retire();
            self.arena.deinit();
            return err;
        };
        issued.started = true;
    }

    fn handsOriginal(work: tasks.Work) bool {
        return work.recovery == null and work.operation != .workspace_build and
            work.operation != .frozen_capture;
    }
    fn rederiveWork(
        self: *Worker,
        saved: @import("state.zig").Reconciliation,
        request: data.invocation.Request,
        payload: []const u8,
    ) !tasks.WorkResult {
        const ctx: registry.RederivationContext = .{
            .allocator = self.arena.allocator(),
            .task = self.work.task,
            .profile = self.work.profile,
            .cancellation = &self.cancellation,
        };
        if (self.cancellation.load(.acquire)) return .{ .rederived = .unavailable };
        const adapter = self.work.entry.declaration.recovery orelse return .{
            .failure = error.UnsupportedRecovery,
        };
        const rederive = adapter.rederive orelse return .{
            .failure = error.UnsupportedRecovery,
        };
        const finding = rederive(
            ctx,
            registry.RecoveryInput.fromReconciliation(
                saved,
                request.request_identity,
                self.work.entry.declaration.inference,
            ),
            payload,
            self.work.prepared,
        ) catch |err| return switch (err) {
            error.Canceled => .{ .rederived = .unavailable },
            else => .{ .failure = err },
        };
        return .{ .rederived = finding };
    }
    fn lookupWork(
        self: *Worker,
        ctx: registry.Context,
        request: data.invocation.Request,
        payload: []const u8,
        body: []const u8,
    ) !tasks.WorkResult {
        var saved = try @import("protean_contracts").decodeOwned(
            @import("state.zig").Reconciliation,
            ctx.allocator,
            body,
        );
        defer saved.deinit();
        const adapter = self.work.entry.declaration.recovery orelse
            return error.UnsupportedRecovery;
        const lookup = adapter.lookup orelse return error.UnsupportedRecovery;
        const input = registry.RecoveryInput.fromReconciliation(
            saved.value,
            request.request_identity,
            self.work.entry.declaration.inference,
        );
        const probe = try self.beforeHandoff();
        return .{
            .acquired = try lookup.acquire(
                try self.send_gate.admitLookup(
                    ctx,
                    self.work.sealed_at,
                    &self.invoked,
                    if (probe) |control| &control.held else null,
                ),
                input,
                payload,
                self.work.prepared,
            ),
        };
    }
    fn invoke(self: *Worker) !tasks.WorkResult {
        const a = self.arena.allocator();
        var request = try data.invocation.decode(data.invocation.Request, a, self.work.request);
        defer request.deinit();
        const payload = try self.work.entry.payload(a, request.value.binding.payload);
        if (self.work.recovery) |item| {
            var saved = try @import("protean_contracts").decodeOwned(
                @import("state.zig").Reconciliation,
                a,
                item.body,
            );
            defer saved.deinit();
            if (saved.value.selection == .rederive)
                return self.rederiveWork(saved.value, request.value, payload);
        }
        const id = std.fmt.bytesToHex(self.work.task, .lower);
        const ctx: registry.Context = .{
            .allocator = a,
            .io = self.io,
            .authority = &self.authority,
            .task_id = &id,
            .profile = self.work.profile,
            .environment = self.environment,
            .checks = self.checks.?,
            .tools = self.tools.runner(),
            .cancellation = &self.cancellation,
        };
        try ctx.checkCancellation();
        if (self.work.operation == .workspace_build) {
            // Compilation has no external delivery. Cancellation is definitely
            // not sent and never invents an uncertain environmental effect.
            return .{
                .acquired = try @import("workspace_build.zig").runObserved(
                    ctx,
                    self.work.prepared orelse return error.InvalidPreparedRequest,
                    self.plan_probe,
                ),
            };
        }
        if (self.work.operation == .frozen_capture and self.work.recovery == null) return .{
            .acquired = try @import("workspace_instrument.zig").frozenCapture(
                a,
                self.work.prepared orelse return error.InvalidPreparedRequest,
            ),
        };
        if (self.work.recovery) |item|
            return self.lookupWork(ctx, request.value, payload, item.body);
        return self.original(ctx, payload);
    }

    fn beforeHandoff(self: *Worker) !?*SendProbe {
        const probe: ?*SendProbe = if (@import("builtin").is_test) self.send_probe else null;
        if (probe) |control| {
            control.before.set(self.io);
            try control.proceed.wait(self.io);
        }
        return probe;
    }

    fn original(self: *Worker, ctx: registry.Context, payload: []const u8) !tasks.WorkResult {
        const probe = try self.beforeHandoff();
        const send = try registry.OriginalCall.init(
            &self.work.entry.declaration,
            self.work.prepared,
            payload,
        );
        const acquired = try self.send_gate.deliver(
            send,
            ctx,
            self.work.sealed_at,
            &self.send,
            &self.invoked,
            if (probe) |control| &control.held else null,
        );
        return switch (acquired) {
            .captured => |bytes| .{ .acquired = bytes },
            .definitely_not_sent => |err| blk: {
                self.invoked = false;
                break :blk err;
            },
            .unknown => |err| err,
        };
    }
    fn execute(self: *Worker) void {
        defer self.notify(&self.done);
        self.result = self.invoke() catch |err| blk: {
            self.failure = err;
            // Failure decoding retained recovery inputs is operational, not
            // evidence that recovery was unavailable or the old effect unsent.
            if (self.work.recovery != null and
                !self.invoked and
                err != error.Canceled)
                break :blk .{ .failure = err };
            if (self.invoked) break :blk .unknown;
            if (registry.environmentFailure(err)) |reason|
                break :blk .{ .not_sent_with_reason = reason };
            break :blk .not_sent;
        };
    }
    fn notify(self: *Worker, event: *std.Io.Event) void {
        event.set(self.io);
        if (self.mailbox) |mailbox| mailbox.signal();
    }
    fn cancelJoin(self: *Worker) void {
        self.future.?.cancel(self.io);
        self.notify(&self.joined);
    }
    /// Cancellation itself may wait for an I/O cancellation point, so joining
    /// runs outside the control-plane loop. The host retains its hard deadline.
    pub fn cancel(self: *Worker) void {
        if (self.future == null or self.cancel_future != null) return;
        self.cancellation.store(true, .release);
        self.cancel_future = self.io.concurrent(cancelJoin, .{self}) catch return;
    }
    pub fn finished(self: *Worker) bool {
        if (self.future == null) return false;
        return self.completion().isSet();
    }
    pub fn completion(self: *Worker) *std.Io.Event {
        return if (self.cancel_future != null) &self.joined else &self.done;
    }
    pub fn join(self: *Worker) !void {
        if (!self.finished()) return error.Busy;
        if (self.cancel_future) |*future| future.await(self.io) else self.future.?.await(self.io);
        self.future = null;
        self.cancel_future = null;
    }
    /// Called after join and durable result/unknown publication by the owner.
    pub fn release(self: *Worker) !void {
        if (self.future != null) return error.Busy;
        self.send.retire();
        if (self.checks) |held| held.release();
        self.checks = null;
        self.arena.deinit();
        self.result = null;
        self.failure = null;
    }
};
