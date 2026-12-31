const std = @import("std");
const tasks = @import("tasks.zig");
const worker_api = @import("worker.zig");
const Worker = worker_api.Worker;
const Mailbox = worker_api.Mailbox;
const jobs = @import("protean_jobs");
const VerificationTurn = @import("certification.zig").VerificationTurn;

pub const Progress = enum { idle, progressed, waiting };
pub const Completion = enum { none, completed, unknown };

pub fn Session(comptime Types: type) type {
    return struct {
        const Self = @This();
        pub const Publication = enum { none, joined, unstarted };
        pub const Slot = struct {
            worker: ?*Worker = null,
            publication: Publication = .none,

            fn occupied(slot: *const Slot) bool {
                const held = slot.worker orelse return false;
                return held.future != null or slot.publication != .none;
            }

            fn ready(slot: *const Slot) bool {
                const held = slot.worker orelse return false;
                if (slot.publication != .none) return true;
                return held.future != null and held.finished();
            }
        };

        service: *tasks.Service(Types),
        slots: []Slot,
        mailbox: Mailbox,
        cursor: usize = 0,

        pub fn init(service: *tasks.Service(Types)) !Self {
            if (!service.attempts.idle() or service.session_attached) return error.Busy;
            const slots = try service.allocator.alloc(Slot, service.attempts.count_max);
            errdefer service.allocator.free(slots);
            @memset(slots, .{});
            var mailbox = try Mailbox.init();
            errdefer mailbox.deinit();
            _ = try reserveSlot(service, slots);
            service.realizations.attach(mailbox);
            service.preparations.attach(mailbox);
            if (service.certifier) |owner| owner.verifier.attach(mailbox);
            service.session_attached = true;
            return .{ .service = service, .slots = slots, .mailbox = mailbox };
        }

        pub fn deinit(self: *Self) !void {
            if (self.busy()) return error.Busy;
            var failure: ?anyerror = null;
            if (self.service.certifier) |owner| {
                owner.drainVerifications() catch |err| {
                    failure = err;
                    owner.discardVerifications();
                };
                owner.verifier.attach(null);
            }
            if (!self.service.namespace.store.fenced) {
                self.barrier() catch |err| {
                    if (failure == null) failure = err;
                };
            }
            for (self.slots) |*slot| if (slot.worker) |held| {
                held.deinit(self.service.allocator) catch |err| {
                    if (failure == null) failure = err;
                };
                slot.worker = null;
            };
            self.service.allocator.free(self.slots);
            self.service.realizations.attach(null);
            self.service.preparations.attach(null);
            self.service.preparations.abandon();
            self.mailbox.deinit();
            self.service.session_attached = false;
            self.* = undefined;
            if (failure) |err| return err;
        }

        pub fn busy(self: *const Self) bool {
            for (self.slots) |*slot| if (slot.occupied()) return true;
            return false;
        }

        pub fn wakeHandle(self: *const Self) c_int {
            return self.mailbox.read_fd;
        }

        pub fn barrier(self: *Self) !void {
            try self.service.namespace.barrier();
        }

        pub fn idleWait(self: *Self, duration: std.Io.Duration) !void {
            try self.barrier();
            for (self.slots) |*slot| if (slot.ready()) return;
            if (self.service.preparations.hasFinished()) return;
            if (self.service.hasConsumableRealization()) return;
            if (self.service.certifier) |owner| if (owner.verifier.completed() != null) return;
            try jobs.wait(self.service.io, &self.mailbox, waitMilliseconds(duration));
        }

        pub fn waitReplays(self: *Self, duration: std.Io.Duration) !void {
            try self.barrier();
            if (self.service.certifier) |owner| if (owner.verifier.completed() != null) return;
            try jobs.wait(self.service.io, &self.mailbox, waitMilliseconds(duration));
        }

        pub fn waitMilliseconds(duration: std.Io.Duration) c_int {
            const limit = @as(i96, std.math.maxInt(c_int)) * std.time.ns_per_ms;
            const nanoseconds = std.math.clamp(duration.nanoseconds, 0, limit);
            return @intCast(@divFloor(nanoseconds + std.time.ns_per_ms - 1, std.time.ns_per_ms));
        }

        pub fn verifying(self: *const Self) bool {
            const owner = self.service.certifier orelse return false;
            for (owner.verifier.active()) |slot| if (slot != null) return true;
            return false;
        }

        pub fn collect(self: *Self, frame: std.mem.Allocator, cancel: bool) !Completion {
            self.mailbox.drain();
            for (self.slots) |*slot| {
                const held = slot.worker orelse continue;
                if (held.future == null or slot.publication != .none) continue;
                if (cancel or try self.service.shouldCancelWork(held.work)) held.cancel();
            }
            for (0..self.slots.len) |offset| {
                const index = (self.cursor + offset) % self.slots.len;
                const slot = &self.slots[index];
                if (!slot.ready()) continue;
                self.cursor = (index + 1) % self.slots.len;
                return self.publish(frame, slot);
            }
            return .none;
        }

        fn publish(self: *Self, frame: std.mem.Allocator, slot: *Slot) !Completion {
            const held = slot.worker.?;
            if (held.future != null) {
                try held.join();
                slot.publication = .joined;
            }
            const result = if (slot.publication == .unstarted)
                tasks.WorkResult.not_sent
            else
                held.result orelse tasks.WorkResult.not_sent;
            const publication = self.service.completeWork(frame, held.work, result);
            if (!self.service.holdsAttempt(held.work)) {
                if (slot.publication == .joined) try held.release();
                slot.publication = .none;
            }
            try publication;
            return if (result == .unknown) .unknown else .completed;
        }

        fn reserveSlot(service: *tasks.Service(Types), slots: []Slot) !?*Slot {
            for (slots) |*slot| if (!slot.occupied()) {
                if (slot.worker == null)
                    slot.worker = try Worker.init(service.allocator, service.io);
                return slot;
            };
            return null;
        }

        pub fn advance(self: *Self, frame: std.mem.Allocator) !Progress {
            const prepared = try self.service.preparations.advance();
            const switched = self.service.serveRealizations(frame);
            var verified = self.service.collectVerifications() catch |err| {
                if (!self.service.namespace.store.fenced) try self.barrier();
                return err;
            };
            const progress = self.advanceRunnable(frame, &verified) catch |err| {
                if (!self.service.namespace.store.fenced) try self.barrier();
                return err;
            };
            if (progress == .progressed) {
                if (self.service.namespace.store.send_gate.waiting()) try self.barrier();
                return progress;
            }
            try self.barrier();
            const started = try self.service.preparations.startQueued();
            const served = prepared or switched or verified.progressed or started;
            return if (served and progress == .idle) .progressed else progress;
        }

        fn advanceRunnable(
            self: *Self,
            frame: std.mem.Allocator,
            verified: *VerificationTurn,
        ) !Progress {
            for (self.slots) |*slot| if (slot.publication != .none) return .waiting;
            if (try self.service.scheduleCertification(.due, verified)) return .progressed;
            const reserved = try reserveSlot(self.service, self.slots);
            return switch (try self.service.pump(frame)) {
                .idle => if (try self.service.scheduleCertification(.idle, verified))
                    .progressed
                else
                    .idle,
                .waiting => .waiting,
                .progressed => .progressed,
                .work => |work| blk: {
                    const slot = reserved orelse return error.InvalidState;
                    self.start(slot, work) catch {
                        slot.publication = .unstarted;
                        _ = try self.publish(frame, slot);
                    };
                    break :blk .progressed;
                },
            };
        }

        fn start(self: *Self, slot: *Slot, work: tasks.Work) !void {
            const held = slot.worker.?;
            held.work = work;
            try held.start(work, self.service, &self.mailbox);
        }

        pub fn tick(self: *Self, frame: std.mem.Allocator) !Progress {
            const completion = self.collect(frame, false) catch |err| {
                if (!self.service.namespace.store.fenced) try self.barrier();
                return err;
            };
            const progress = try self.advance(frame);
            return if (completion != .none and progress == .idle) .progressed else progress;
        }

        pub fn stop(self: *Self) void {
            if (self.service.certifier) |owner| owner.discardVerifications();
        }

        pub fn park(self: *Self, frame: std.mem.Allocator) !void {
            if (self.busy()) return error.Busy;
            try self.service.park(frame);
        }
    };
}
