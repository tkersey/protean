//! The peer transport owns no Store or evaluator. The native owner publishes
//! its signed result after joining; interruption leaves the source frozen.
const std = @import("std");
const p = @import("placement.zig");
const transport = @import("placement_transport.zig");
const contracts = @import("protean_contracts");
pub const Input = union(enum) { move: struct {
    offer: p.Signed(p.Offer),
    path: contracts.Utf8,
}, withdraw: p.Signed(p.Offer), control: struct {
    message: p.Signed(p.Control),
    route: contracts.Vector(p.Succession, null),
    lineage: contracts.Vector(p.ControllerTransition, null),
} };
pub const Result = union(enum) {
    decision: p.Signed(p.Decision),
    report: []u8,
    deferred: p.Subject,
};
pub const Job = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    peer: p.Peer,
    slot: *transport.Slot,
    owned_input: []u8,
    owned_notice: []u8,
    notice_transfer: ?p.Signed(p.NoticeTransfer) = null,
    received: ?[]u8 = null,
    future: std.Io.Future(void) = undefined,
    finished: std.atomic.Value(bool) = .init(false),
    yield_requested: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    result: anyerror!Result = error.NotReady,

    pub fn start(
        a: std.mem.Allocator,
        io: std.Io,
        peer: p.Peer,
        input: Input,
        prepared: p.PreparedNotice,
        peers: *transport.Peers,
    ) !*Job {
        const self = try a.create(Job);
        errdefer a.destroy(self);
        const owned = try contracts.encodeOwned(Input, a, input);
        errdefer a.free(owned);
        const owned_notice = try contracts.encodeOwned(p.Signed(p.Notice), a, prepared.notice);
        errdefer a.free(owned_notice);
        const slot = try peers.claim(a, peer.site);
        errdefer slot.release();
        // Decode inside the worker's arena; no borrowed command payload crosses
        // the caller's scratch lifetime.
        self.* = .{
            .allocator = a,
            .io = io,
            .peer = peer,
            .slot = slot,
            .owned_input = owned,
            .owned_notice = owned_notice,
            .notice_transfer = prepared.transfer,
        };
        self.future = try io.concurrent(run, .{self});
        return self;
    }
    fn exchange(self: *Job) !Result {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const reused = self.slot.connected();
        var connection = try self.slot.open(
            self.allocator,
            self.io,
            self.peer,
            &self.cancelled,
        );
        var retain = false;
        defer self.slot.finishRetaining(retain);
        self.reconcile(arena.allocator(), connection) catch |err| {
            if (!reused or err != error.PeerDisconnected) return err;
            connection = try self.slot.reopen(
                self.allocator,
                self.io,
                self.peer,
                &self.cancelled,
            );
            try self.reconcile(arena.allocator(), connection);
        };
        var input = try contracts.decodeOwned(Input, arena.allocator(), self.owned_input);
        defer input.deinit();
        return switch (input.value) {
            .move => |move| .{ .decision = self.transfer(connection, move) catch |err| {
                if (err == error.PreparationPending) {
                    retain = true;
                    return .{ .deferred = move.offer.value.intent.subject };
                }
                return err;
            } },
            .withdraw => |offer| withdrawn: {
                const json = try connection.request(arena.allocator(), .{ .refuse = .{
                    .peer = .{ .bytes = connection.channel.remote_name },
                    .offer = offer,
                    .reason = .withdrawn,
                } });
                const decision = try @import("values.zig").fromJson(
                    p.Signed(p.Decision),
                    arena.allocator(),
                    json,
                );
                try p.matchDecision(arena.allocator(), offer.value, decision);
                break :withdrawn .{ .decision = decision };
            },
            .control => |selected| self.exchangeControl(
                arena.allocator(),
                connection,
                selected,
            ) catch |err| {
                if (err != error.WorkRetryPending or !selected.message.value.parent_stopped)
                    return err;
                try self.io.sleep(.fromMilliseconds(100), .awake);
                retain = true;
                return .{ .deferred = selected.message.value.subject };
            },
        };
    }
    fn transfer(
        self: *Job,
        connection: anytype,
        move: @FieldType(Input, "move"),
    ) !p.Signed(p.Decision) {
        while (true) { // tiger: event-loop -- retry pending transfer until yield
            var attempt = std.heap.ArenaAllocator.init(self.allocator);
            defer attempt.deinit();
            const a = attempt.allocator();
            return connection.transfer(a, move.offer, move.path.bytes) catch |err| {
                if (err != error.PreparationPending) return err;
                try self.io.sleep(.fromMilliseconds(100), .awake);
                if (self.yield_requested.load(.acquire)) return err;
                continue;
            };
        }
    }
    fn reconcile(self: *Job, a: std.mem.Allocator, connection: *transport.Connection) !void {
        var notice = try contracts.decodeOwned(p.Signed(p.Notice), a, self.owned_notice);
        defer notice.deinit();
        const received = try connection.reconcilePrepared(
            a,
            notice.value,
            self.notice_transfer,
            self.owned_notice,
        );
        self.received = try contracts.encodeOwned(p.Signed(p.Notice), self.allocator, received);
    }
    fn exchangeControl(
        self: *Job,
        a: std.mem.Allocator,
        connection: *transport.Connection,
        selected: @FieldType(Input, "control"),
    ) !Result {
        const control = selected.message;
        const remote = try @import("values.zig").fromJson(
            ?p.Custody,
            a,
            try connection.request(a, .{ .status = .{ .task = control.value.subject.task } }),
        ) orelse return error.InvalidTransfer;
        for (selected.lineage.items) |succession| {
            if (succession.epoch() <= remote.epoch) continue;
            switch (succession) {
                .move => |move| _ = try connection.request(
                    a,
                    .{ .follow_controller_proof = .{
                        .offer = move.offer,
                        .decision = move.decision,
                    } },
                ),
                .behavior => |behavior| _ = try connection.request(a, .{
                    .follow_controller_behavior = behavior,
                }),
            }
        }
        const head = try p.routeHead(a, control.value, selected.route.items);
        if (!std.meta.eql(head.site, self.peer.site)) return error.InvalidRemoteCommand;
        const json = try connection.request(a, .{ .resolve_control = .{
            .peer = .{ .bytes = connection.channel.remote_name },
            .control = control,
            .route = selected.route,
        } });
        const resolution = try @import("values.zig").fromJson(p.ControlResolution, a, json);
        switch (resolution) {
            .report => |report| try p.matchReport(
                a,
                control.value,
                selected.route.items,
                report,
            ),
            .next => |next| _ = try p.routeNext(a, control.value.subject, head, next),
        }
        return .{
            .report = try contracts.encodeOwned(
                p.ControlResolution,
                self.allocator,
                resolution,
            ),
        };
    }

    fn run(self: *Job) void {
        self.result = self.exchange();
        self.finished.store(true, .release);
    }
    pub fn stop(self: *Job) void {
        self.cancelled.store(true, .release);
        self.future.await(self.io);
    }
    pub fn deinit(self: *Job) void {
        self.stop();
        self.slot.release();
        if (self.result) |result| switch (result) {
            .report => |bytes| self.allocator.free(bytes),
            .decision, .deferred => {},
        } else |_| {}
        self.allocator.free(self.owned_input);
        self.allocator.free(self.owned_notice);
        if (self.received) |bytes| self.allocator.free(bytes);
        self.allocator.destroy(self);
    }
};

test "placement transport cancellation joins without claiming a decision" {
    const peer: p.Peer = .{
        .name = "unavailable",
        .site = std.mem.zeroes(p.Site),
        .native_build = @splat(0),
        .compatibility = std.mem.zeroes(p.Compatibility),
        .resource_binding = @splat(0),
        .disclosure_policy = @splat(0),
        .context = undefined,
        .disclose = struct {
            fn check(
                _: *anyopaque,
                _: p.Subject,
                _: []const @import("state.zig").Reference,
            ) !void {}
        }.check,
        .channel = .{ .argv = &.{"/usr/bin/false"}, .remote_name = "source", .timeout_ms = 1000 },
    };
    var peers: transport.Peers = .{};
    defer peers.deinit(std.testing.allocator);
    const job = try Job.start(
        std.testing.allocator,
        std.testing.io,
        peer,
        .{ .move = .{ .offer = std.mem.zeroes(
            p.Signed(p.Offer),
        ), .path = .{ .bytes = "unused" } } },
        .{ .notice = std.mem.zeroes(p.Signed(p.Notice)) },
        &peers,
    );
    job.deinit();
}

test "placement transport asks a busy destination again after a pause" {
    const Busy = struct {
        calls: usize = 0,
        fn transfer(
            self: *@This(),
            _: std.mem.Allocator,
            _: p.Signed(p.Offer),
            _: []const u8,
        ) !p.Signed(p.Decision) {
            self.calls += 1;
            return if (self.calls < 3) error.PreparationPending else error.InvalidTransfer;
        }
    };
    var job: Job = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .peer = undefined,
        .slot = undefined,
        .owned_input = undefined,
        .owned_notice = undefined,
    };
    var busy: Busy = .{};
    const started = std.Io.Clock.awake.now(std.testing.io);
    try std.testing.expectError(error.InvalidTransfer, job.transfer(&busy, .{
        .offer = std.mem.zeroes(p.Signed(p.Offer)),
        .path = .{ .bytes = "unused" },
    }));
    const waited = std.Io.Clock.awake.now(std.testing.io).nanoseconds - started.nanoseconds;
    try std.testing.expectEqual(@as(usize, 3), busy.calls);
    try std.testing.expect(waited >= 200 * std.time.ns_per_ms);
    job.yield_requested.store(true, .release);
    busy.calls = 0;
    try std.testing.expectError(error.PreparationPending, job.transfer(&busy, .{
        .offer = std.mem.zeroes(p.Signed(p.Offer)),
        .path = .{ .bytes = "unused" },
    }));
    try std.testing.expectEqual(1, busy.calls);
}

test "staged placement keeps one peer across turns and releases it after the last decision" {
    const a = std.testing.allocator;
    var peers: transport.Peers = .{};
    defer peers.deinit(a);
    const site = std.mem.zeroes(p.Site);
    const first = try peers.claim(a, site);
    try std.testing.expectError(error.PeerBusy, peers.claim(a, site));
    var cancelled: std.atomic.Value(bool) = .init(false);
    first.connection = .{
        .allocator = a,
        .io = std.testing.io,
        .child = std.mem.zeroes(std.process.Child),
        .channel = .{ .argv = &.{}, .remote_name = "peer" },
        .site = site,
        .frame = try a.alloc(u8, 1),
        .cancelled = &cancelled,
    };
    const one: p.Digest = @splat(1);
    const two: p.Digest = @splat(2);
    try first.connection.?.staged.put(a, one, @splat(3));
    try first.connection.?.staged.put(a, two, @splat(4));
    first.finish();
    first.release();
    const next = try peers.claim(a, site);
    try std.testing.expectEqual(first, next);
    try std.testing.expect(next.connection.?.cancelled == null);
    try std.testing.expect(next.connection.?.staged.remove(one));
    next.finish();
    try std.testing.expect(next.connection.?.staged.remove(two));
    next.finishRetaining(true);
    try std.testing.expect(next.connection != null);
    next.connection.?.usable = false;
    next.finishRetaining(true);
    try std.testing.expect(next.connection == null);
    next.release();
}
