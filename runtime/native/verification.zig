const std = @import("std");
const builtin = @import("builtin");
const runner = @import("certification_runner.zig");
const Mailbox = @import("worker.zig").Mailbox;
const jobs = @import("protean_jobs");
const assert = std.debug.assert;

pub const allocator = std.heap.smp_allocator;
pub const jobs_max = 4;
pub const whole_cpu_us: u64 = 600 * std.time.us_per_s;
pub const refused_ms: i64 = 100;

pub const Point = enum { started };

const Gate = if (builtin.is_test) ?*const fn (Point) void else void;
pub var gate: Gate = if (builtin.is_test) null else {};

pub const Input = struct {
    replay: runner.Input,
    cpu_us: u64,
    stalls: u64,

    fn owned(borrowed: Input) !Input {
        var copy = borrowed;
        copy.replay.runtime = try allocator.dupe(u8, borrowed.replay.runtime);
        errdefer allocator.free(copy.replay.runtime);
        copy.replay.image = try allocator.dupe(u8, borrowed.replay.image);
        errdefer allocator.free(copy.replay.image);
        copy.replay.record = try allocator.dupe(u8, borrowed.replay.record);
        errdefer allocator.free(copy.replay.record);
        copy.replay.cursor = try allocator.dupe(u8, borrowed.replay.cursor);
        return copy;
    }

    fn deinit(self: Input) void {
        allocator.free(self.replay.runtime);
        allocator.free(self.replay.image);
        allocator.free(self.replay.record);
        allocator.free(self.replay.cursor);
    }
};

pub const Result = struct {
    finished: runner.Finished,
    thread_cpu: u64,
    completed_at: std.Io.Timestamp,
};

const Phase = enum(u8) { running, finished };

fn threadCpu(io: std.Io) u64 {
    const nanoseconds = std.Io.Clock.cpu_thread.now(io).nanoseconds;
    return std.math.cast(u64, @max(0, nanoseconds)) orelse std.math.maxInt(u64);
}

pub fn Verifications(comptime Ticket: type) type {
    return struct {
        const Self = @This();

        pub const Job = struct {
            owner: *Self,
            ticket: Ticket,
            input: Input,
            on_start: Gate,
            result: Result = .{
                .finished = .{ .output = .{ .retry = .operational }, .child_cpu = 0 },
                .thread_cpu = 0,
                .completed_at = .zero,
            },
            phase: std.atomic.Value(Phase) = .init(.running),
            thread: ?jobs.Thread = null,

            fn run(job: *Job) void {
                if (comptime builtin.is_test) {
                    if (job.on_start) |hook| hook(.started);
                }
                const io = job.owner.io;
                const started = threadCpu(io);
                const input = job.input;
                const done = runner.runUntil(
                    allocator,
                    input.replay,
                    input.cpu_us,
                    input.stalls,
                    &job.owner.stopping,
                ) catch runner.Finished{ .output = .{ .retry = .operational }, .child_cpu = 0 };
                if (builtin.is_test and done.output == .verdict) {
                    if (done.output.verdict == .agreement)
                        if (job.owner.before_agreement) |hold| hold();
                }
                job.result = .{
                    .finished = done,
                    .thread_cpu = threadCpu(io) -| started,
                    .completed_at = std.Io.Clock.awake.now(io),
                };
                job.phase.store(.finished, .release);
                job.owner.signal();
            }

            pub fn finished(job: *const Job) bool {
                return job.phase.load(.acquire) == .finished;
            }

            fn destroy(job: *Job) void {
                if (job.thread) |thread| thread.join();
                const output = job.result.finished.output;
                if (output == .cursor) allocator.free(output.cursor.bytes);
                if (job.result.finished.measured) |bytes| allocator.free(bytes);
                job.input.deinit();
                allocator.destroy(job);
            }
        };

        io: std.Io,
        lock: std.Io.Mutex = .init,
        wake: ?Mailbox = null,
        stopping: std.atomic.Value(bool) = .init(false),
        jobs: [jobs_max]?*Job = @splat(null),
        refused_until: i64 = 0,
        before_agreement: if (builtin.is_test) ?*const fn () void else void =
            if (builtin.is_test) null else {},
        fail_prepare: if (builtin.is_test) bool else void = if (builtin.is_test) false else {},

        pub fn init(io: std.Io) Self {
            return .{ .io = io };
        }

        pub fn attach(self: *Self, wake: ?Mailbox) void {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            self.wake = wake;
        }

        pub fn asynchronous(self: *const Self) bool {
            return self.wake != null;
        }

        fn signal(self: *Self) void {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            if (self.wake) |mailbox| mailbox.signal();
        }

        pub fn vacant(self: *const Self) bool {
            if (self.refused_until != 0 and self.awake() < self.refused_until) return false;
            for (self.jobs) |slot| if (slot == null) return true;
            return false;
        }

        pub fn running(self: *const Self) bool {
            for (self.jobs) |slot| if (slot) |job| if (!job.finished()) return true;
            return false;
        }

        pub fn active(self: *const Self) []const ?*Job {
            return &self.jobs;
        }

        fn awake(self: *const Self) i64 {
            return std.Io.Clock.awake.now(self.io).toMilliseconds();
        }

        pub fn start(self: *Self, ticket: Ticket, input: Input) !?*Job {
            var prepared = try self.prepare(input);
            defer prepared.deinit();
            return prepared.launch(ticket);
        }

        pub fn prepare(self: *Self, input: Input) !Prepared {
            assert(self.wake != null);
            const slot = for (&self.jobs) |*slot| {
                if (slot.* == null) break slot;
            } else return error.VerifierCapacity;
            const job = try allocator.create(Job);
            errdefer allocator.destroy(job);
            if (builtin.is_test and self.fail_prepare) return error.OutOfMemory;
            return .{ .owner = self, .slot = slot, .storage = job, .input = try input.owned() };
        }

        pub const Prepared = struct {
            owner: *Self,
            slot: *?*Job,
            storage: ?*Job,
            input: Input,

            pub fn deinit(prepared: *Prepared) void {
                const job = prepared.storage orelse return;
                prepared.input.deinit();
                allocator.destroy(job);
                prepared.storage = null;
            }

            pub fn launch(prepared: *Prepared, ticket: Ticket) ?*Job {
                const owner = prepared.owner;
                const job = prepared.storage.?;
                assert(prepared.slot.* == null);
                job.* = .{
                    .owner = owner,
                    .ticket = ticket,
                    .input = prepared.input,
                    .on_start = gate,
                };
                job.thread = jobs.spawn(.verification, Job.run, job) catch {
                    owner.refused_until = owner.awake() + refused_ms;
                    return null;
                };
                owner.refused_until = 0;
                prepared.storage = null;
                prepared.slot.* = job;
                return job;
            }
        };

        pub fn completed(self: *const Self) ?usize {
            for (self.jobs, 0..) |slot, index| if (slot) |job| {
                if (job.finished()) return index;
            };
            return null;
        }

        pub fn release(self: *Self, index: usize) void {
            const job = self.jobs[index].?;
            assert(job.finished());
            self.jobs[index] = null;
            job.destroy();
        }

        pub fn join(self: *Self) void {
            for (self.jobs) |slot| if (slot) |job| if (job.thread) |thread| {
                thread.join();
                job.thread = null;
            };
        }

        pub fn halt(self: *Self) void {
            self.stopping.store(true, .release);
            self.join();
        }

        pub fn discard(self: *Self) void {
            self.halt();
            for (&self.jobs) |*slot| if (slot.*) |job| {
                slot.* = null;
                job.destroy();
            };
            self.stopping.store(false, .release);
        }
    };
}
