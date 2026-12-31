const std = @import("std");
const builtin = @import("builtin");
const c = @import("native_c");
const kosmos = @import("kosmos");
const C = kosmos.Diagnostics.Certification;
const replay_seam = @import("replay_seam.zig");
const Reason = @FieldType(@FieldType(C.Verdict, "incomplete"), "reason");

const cpu_quantum = std.time.ns_per_s / 2;
pub const accounting_margin = std.time.ns_per_s;
pub const minimum_charge = cpu_quantum + accounting_margin;
const watchdog_limit: u64 = 100_000_000;
pub const cpu_us_max = watchdog_limit * std.time.us_per_s;
pub const maximum_charge = watchdog_limit * std.time.ns_per_s + accounting_margin;
pub const watchdog_factor: u64 = 4;

pub fn validCharge(ns: u64) bool {
    return ns >= minimum_charge and ns <= maximum_charge and ns % cpu_quantum == 0;
}

pub const Input = struct {
    key: @import("protean_evaluator").AttemptKey,
    artifact: [32]u8,
    authorized: [32]u8,
    runtime: []const u8,
    image: []const u8,
    record: []const u8,
    cursor: []const u8,
    fuel: u64,
    burn: u64 = 0,
    spin: u64 = 0,
    kill: bool = false,
    cpu_limit: ?u64 = null,
    measure: bool = false,
};

const Header = extern struct {
    issuer: u64,
    sequence: u64,
    artifact: [32]u8,
    authorized: [32]u8,
    sizes: [4]u64,
    fuel: u64,
    burn: u64,
    spin: u64,
    kill: u64,
};

const Cursor = struct { bytes: []u8, digest: [32]u8 };
pub const Retry = enum { operational, exhausted, hung, restricted };
pub const Output = union(enum) {
    verdict: C.Verdict,
    cursor: Cursor,
    retry: Retry,
};
pub const Finished = struct { output: Output, child_cpu: ?u64, measured: ?[]u8 = null };
pub const Measured = struct {
    binding: C.Binding,
    from: u64,
    next: u64,
    end: ?C.End,
    records: []C.Measured,
};
const Response = extern struct { cursor_bytes: u64, verdict_bytes: u64 };
const poll_ms = 100;
const worker_port: Port = .{ .fd = 0 };

const Port = struct {
    fd: c_int,
    stop: ?*const std.atomic.Value(bool) = null,

    fn ready(port: Port, events: c_short) !void {
        const stop = port.stop orelse return error.WorkerDisconnected;
        while (!stop.load(.acquire)) {
            var descriptor: c.struct_pollfd = .{ .fd = port.fd, .events = events, .revents = 0 };
            const count = c.poll(&descriptor, 1, poll_ms);
            if (count > 0) return;
            if (count < 0 and std.c.errno(count) != .INTR) return error.WorkerDisconnected;
        }
        return error.Stopped;
    }

    fn settle(port: Port, count: isize, events: c_short) !void {
        if (count == 0) return error.WorkerDisconnected;
        switch (std.c.errno(count)) {
            .INTR => {},
            .AGAIN => try port.ready(events),
            else => return error.WorkerDisconnected,
        }
    }
};

fn receive(port: Port, bytes: []u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = c.read(port.fd, bytes[offset..].ptr, bytes.len - offset);
        if (count > 0) {
            offset += @intCast(count);
        } else try port.settle(count, c.POLLIN);
    }
}

fn send(port: Port, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = c.protean_replay_send(port.fd, bytes[offset..].ptr, bytes.len - offset);
        if (count > 0) {
            offset += @intCast(count);
        } else try port.settle(count, c.POLLOUT);
    }
}

fn recvAllocated(a: std.mem.Allocator, port: Port, size: u64) ![]u8 {
    const bytes = try a.alloc(u8, std.math.cast(usize, size) orelse return error.Overflow);
    errdefer a.free(bytes);
    try receive(port, bytes);
    return bytes;
}

fn transmit(port: Port, input: Input) !void {
    const header: Header = .{
        .issuer = input.key.issuer,
        .sequence = input.key.sequence,
        .artifact = input.artifact,
        .authorized = input.authorized,
        .sizes = .{ input.runtime.len, input.image.len, input.record.len, input.cursor.len },
        .fuel = input.fuel,
        .burn = input.burn,
        .spin = input.spin,
        .kill = @intFromBool(input.kill),
    };
    try send(port, std.mem.asBytes(&header));
    if (comptime replay_seam.enabled) {
        const measure: u64 = @intFromBool(input.measure);
        try send(port, std.mem.asBytes(&measure));
    }
    for ([4][]const u8{ input.runtime, input.image, input.record, input.cursor }) |part|
        try send(port, part);
}

fn response(a: std.mem.Allocator, port: Port) !Output {
    var sizes: Response = undefined;
    try receive(port, std.mem.asBytes(&sizes));
    if (sizes.cursor_bytes > 0) {
        if (sizes.verdict_bytes != 0) return error.InvalidResponse;
        const bytes = try recvAllocated(a, port, sizes.cursor_bytes);
        const digest = @import("protean_content").digest(bytes);
        return .{ .cursor = .{ .bytes = bytes, .digest = digest } };
    }
    if (sizes.verdict_bytes == 0) return error.InvalidResponse;
    const bytes = try recvAllocated(a, port, sizes.verdict_bytes);
    defer a.free(bytes);
    var parsed = try std.json.parseFromSlice(C.Verdict, a, bytes, .{});
    defer parsed.deinit();
    return .{ .verdict = parsed.value };
}

fn trailer(a: std.mem.Allocator, port: Port) !?[]u8 {
    if (comptime !replay_seam.enabled) return null;
    var size: u64 = undefined;
    try receive(port, std.mem.asBytes(&size));
    if (size == 0) return null;
    return try recvAllocated(a, port, size);
}

const Exchanged = struct {
    output: Output = .{ .retry = .operational },
    measured: ?[]u8 = null,

    fn release(self: *Exchanged, a: std.mem.Allocator) void {
        if (self.output == .cursor) a.free(self.output.cursor.bytes);
        if (self.measured) |bytes| a.free(bytes);
        self.* = .{};
    }
};

fn exchange(a: std.mem.Allocator, port: Port) Exchanged {
    const answered = response(a, port) catch return .{};
    const measured = trailer(a, port) catch {
        if (answered == .cursor) a.free(answered.cursor.bytes);
        return .{};
    };
    return .{ .output = answered, .measured = measured };
}

const End = enum {
    closed,
    stopped,
    failed,

    fn reap(end: End, child: c.struct_protean_replay_child, cost: *u64) c_int {
        _ = c.close(child.channel);
        return switch (end) {
            .closed => c.protean_replay_wait(child, cost),
            .stopped, .failed => c.protean_replay_abort(child, cost),
        };
    }
};

fn conclude(port: Port, sent: bool) End {
    if (port.stop.?.load(.acquire)) return .stopped;
    if (!sent and c.shutdown(port.fd, c.SHUT_WR) != 0) return .failed;
    var scratch: [256]u8 = undefined;
    while (!port.stop.?.load(.acquire)) {
        const count = c.read(port.fd, &scratch, scratch.len);
        if (count > 0) continue;
        if (count == 0) return .closed;
        port.settle(count, c.POLLIN) catch |err|
            return if (err == error.Stopped) .stopped else .failed;
    }
    return .stopped;
}

test "truncated replay replies cannot publish a cursor or settle a verdict" {
    const a = std.testing.allocator;
    const verdict: C.Verdict = .{ .incomplete = .{
        .key = .{ .issuer = 1, .sequence = 2 },
        .reason = .origin,
    } };
    const encoded = try std.json.Stringify.valueAlloc(a, verdict, .{});
    defer a.free(encoded);
    const cursor = "next";
    const measured = "{}";
    const size: u64 = measured.len;
    for ([_]bool{ false, true }) |final| {
        const header: Response = .{
            .cursor_bytes = if (final) 0 else cursor.len,
            .verdict_bytes = if (final) encoded.len else 0,
        };
        const reply = try std.mem.concat(a, u8, &.{
            std.mem.asBytes(&header),
            if (final) encoded else cursor,
            std.mem.asBytes(&size),
            measured,
        });
        defer a.free(reply);
        for (0..reply.len + 1) |sent| {
            var fds: [2]c_int = undefined;
            try std.testing.expectEqual(0, c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &fds));
            defer _ = c.close(fds[0]);
            defer _ = c.close(fds[1]);
            try send(.{ .fd = fds[0] }, reply[0..sent]);
            try std.testing.expectEqual(0, c.shutdown(fds[0], c.SHUT_WR));
            var result = exchange(a, .{ .fd = fds[1] });
            defer result.release(a);
            if (sent < reply.len) {
                try std.testing.expectEqualDeep(Output{ .retry = .operational }, result.output);
                try std.testing.expect(result.measured == null);
            } else {
                try std.testing.expectEqualStrings(measured, result.measured.?);
                if (final) {
                    try std.testing.expectEqualDeep(verdict, result.output.verdict);
                } else try std.testing.expectEqualStrings(cursor, result.output.cursor.bytes);
            }
        }
    }
}

test "a partial replay header releases the worker before its watchdog" {
    var child: c.struct_protean_replay_child = undefined;
    try std.testing.expectEqual(0, c.protean_replay_launch(std.time.us_per_s, 4, &child));
    const stop: std.atomic.Value(bool) = .init(false);
    const port: Port = .{ .fd = child.channel, .stop = &stop };
    const partial = c.protean_replay_send(port.fd, "x", 1);
    const end = conclude(port, false);
    var cost: u64 = std.math.maxInt(u64);
    const status = end.reap(child, &cost);
    try std.testing.expectEqual(1, partial);
    try std.testing.expectEqual(.closed, end);
    try std.testing.expectEqual(c.PROTEAN_REPLAY_OPERATIONAL, status);
    try std.testing.expect(cost < std.math.maxInt(u64));
}

pub fn runUntil(
    a: std.mem.Allocator,
    input: Input,
    cpu_us: u64,
    stalls: u64,
    stop: *const std.atomic.Value(bool),
) !Finished {
    std.debug.assert(cpu_us > 0 and cpu_us <= cpu_us_max);
    if (stop.load(.acquire)) return error.Stopped;
    const limit = inheritedSeconds(input) catch return error.WorkerUnavailable;
    const restricted = secondsOf(cpu_us) > limit;
    const granted = if (restricted) limit *| std.time.us_per_s else cpu_us;
    var child: c.struct_protean_replay_child = undefined;
    if (c.protean_replay_launch(granted, watchdog(secondsOf(cpu_us), stalls), &child) != 0)
        return error.WorkerUnavailable;
    const port: Port = .{ .fd = child.channel, .stop = stop };
    const sent = if (transmit(port, input)) true else |_| false;
    var exchanged: Exchanged = if (sent) exchange(a, port) else .{};
    const end = conclude(port, sent);
    var cost: u64 = 0;
    const status = end.reap(child, &cost);
    if (end != .closed or status != 0) exchanged.release(a);
    if (end == .stopped) return error.Stopped;
    if (status == c.PROTEAN_REPLAY_FOREIGN) {
        exchanged.output = .{ .verdict = .{
            .incomplete = .{ .key = input.key.raw(), .reason = .origin },
        } };
    } else if (status != 0) {
        exchanged.output = .{ .retry = failure(status, restricted, cost, granted) };
    }
    return .{
        .output = exchanged.output,
        .child_cpu = if (status >= 0) cost else null,
        .measured = exchanged.measured,
    };
}

pub const hard_kill_margin = 50 * std.time.ns_per_ms;

pub fn failure(status: c_int, restricted: bool, cost: u64, granted_us: u64) Retry {
    if (status == 3) return .hung;
    const threshold = switch (status) {
        c.PROTEAN_REPLAY_KILLED => secondsOf(granted_us) *| std.time.ns_per_s -| hard_kill_margin,
        1 => granted_us *| std.time.ns_per_us / 2,
        else => return .operational,
    };
    if (cost < threshold) return .operational;
    return if (restricted) .restricted else .exhausted;
}

fn inheritedSeconds(input: Input) !u64 {
    if (builtin.is_test) if (input.cpu_limit) |seconds| return seconds;
    return (try std.posix.getrlimit(.CPU)).cur;
}

fn secondsOf(cpu_us: u64) u64 {
    return 1 + (cpu_us - 1) / std.time.us_per_s;
}

pub fn widens(cpu_us: u64, stalls: u64) bool {
    const seconds = secondsOf(cpu_us);
    return watchdog(seconds, stalls +| 1) > watchdog(seconds, stalls);
}

fn watchdog(seconds: u64, stalls: u64) u64 {
    const base = std.math.mul(u64, seconds, watchdog_factor) catch return watchdog_limit;
    const shift: u6 = @intCast(@min(stalls, 63));
    const widened = std.math.shlExact(u64, base, shift) catch return watchdog_limit;
    return @min(widened, watchdog_limit);
}

fn verify(context: *anyopaque, digest: [32]u8) error{UnauthorizedCapsule}!void {
    const admitted: *const [32]u8 = @ptrCast(@alignCast(context));
    if (!std.mem.eql(u8, admitted, &digest)) return error.UnauthorizedCapsule;
}

fn worker() !void {
    const a = std.heap.c_allocator;
    var header: Header = undefined;
    try receive(worker_port, std.mem.asBytes(&header));
    var measure: u64 = 0;
    if (comptime replay_seam.enabled) try receive(worker_port, std.mem.asBytes(&measure));
    if (builtin.is_test and header.spin > 0) spinCpu(header.spin);
    if (builtin.is_test and header.kill == 1) _ = std.c.raise(.KILL);
    if (builtin.is_test and header.burn == 1) {
        var now: std.c.timespec = undefined;
        while (std.c.clock_gettime(.PROCESS_CPUTIME_ID, &now) == 0) {
            if (now.sec >= 2 and (now.sec > 2 or now.nsec >= 250_000_000)) break;
        }
    }
    if (builtin.is_test and header.burn > 1) {
        var stall: std.c.timespec = .{
            .sec = @intCast(header.burn / std.time.ms_per_s),
            .nsec = @intCast(header.burn % std.time.ms_per_s * std.time.ns_per_ms),
        };
        for (0..64) |_| if (std.c.nanosleep(&stall, &stall) == 0) break;
    }
    var parts: [4][]u8 = undefined;
    for (&parts, header.sizes) |*part, size| part.* = try recvAllocated(a, worker_port, size);
    const host = try C.createHost(a, .{
        .prepared = 1,
        .runtime = 1,
        .resident = 0,
    }, 1);
    const key: C.Key = .{ .issuer = header.issuer, .sequence = header.sequence };
    const runtime = host.admitRuntime(a, parts[0], header.artifact) catch |err|
        return settle(a, key, err, .origin);
    const approval = host.approval(runtime, a) catch |err| return settle(a, key, err, .origin);
    const policy = approval.policy();
    const prepared = host.prepareWithRuntime(a, parts[1], runtime, policy) catch |err|
        return settle(a, key, err, .origin);
    const replay = if (parts[3].len == 0)
        C.openReplay(host, prepared, a, parts[2]) catch |err| return settle(a, key, err, .capture)
    else
        C.restoreReplay(host, prepared, a, parts[2], parts[3], .{
            .context = &header.authorized,
            .verify = verify,
        }) catch |err| return settle(a, key, err, .restore);
    const position = if (measure == 1) try C.replayPosition(host, replay) else null;
    const storage = if (position) |at| try a.alloc(C.Measured, at.steps - at.next) else null;
    const result = C.advanceReplay(host, replay, header.fuel, storage) catch |err|
        return settle(a, key, err, .restore);
    const measured: ?Measured = if (storage) |held| .{
        .binding = result.binding,
        .from = position.?.next,
        .next = result.next,
        .end = result.end,
        .records = held[0..result.measured],
    } else null;
    if (result.verdict) |verdict| return sendVerdict(a, verdict, measured);
    const cursor = try C.saveReplay(host, replay, a);
    const reply: Response = .{ .cursor_bytes = cursor.len, .verdict_bytes = 0 };
    try send(worker_port, std.mem.asBytes(&reply));
    try send(worker_port, cursor);
    try sendTrailer(a, measured);
}

fn spinCpu(milliseconds: u64) void {
    var now: std.c.timespec = undefined;
    const limit = milliseconds * std.time.ns_per_ms;
    while (std.c.clock_gettime(.PROCESS_CPUTIME_ID, &now) == 0) {
        const seconds: u64 = @intCast(now.sec);
        const spent = seconds * std.time.ns_per_s + @as(u64, @intCast(now.nsec));
        if (spent >= limit) break;
    }
}

fn settle(a: std.mem.Allocator, key: C.Key, err: anyerror, reason: Reason) !void {
    if (@import("protean_evaluator").Failure.of(err).deferrable()) return err;
    return sendVerdict(a, .{ .incomplete = .{ .key = key, .reason = reason } }, null);
}

fn sendVerdict(a: std.mem.Allocator, verdict: C.Verdict, measured: ?Measured) !void {
    const bytes = try std.json.Stringify.valueAlloc(a, verdict, .{});
    defer a.free(bytes);
    const reply: Response = .{ .cursor_bytes = 0, .verdict_bytes = bytes.len };
    try send(worker_port, std.mem.asBytes(&reply));
    try send(worker_port, bytes);
    try sendTrailer(a, measured);
}

fn sendTrailer(a: std.mem.Allocator, measured: ?Measured) !void {
    if (comptime !replay_seam.enabled) return;
    const slice = measured orelse {
        const empty: u64 = 0;
        return send(worker_port, std.mem.asBytes(&empty));
    };
    const bytes = try std.json.Stringify.valueAlloc(a, slice, .{});
    defer a.free(bytes);
    const size: u64 = bytes.len;
    try send(worker_port, std.mem.asBytes(&size));
    try send(worker_port, bytes);
}

export fn protean_replay_worker() callconv(.c) c_int {
    worker() catch return 1;
    return 0;
}

test "E16 F1 replay charge and CPU caps stay within watchdog_limit" {
    try std.testing.expectEqual(watchdog_limit * std.time.us_per_s, cpu_us_max);
    try std.testing.expectEqual(
        watchdog_limit * std.time.ns_per_s + accounting_margin,
        maximum_charge,
    );
    try std.testing.expectEqual(@as(u64, 0), maximum_charge % cpu_quantum);
    try std.testing.expectEqual(
        cpu_us_max,
        (maximum_charge - accounting_margin) / std.time.ns_per_us,
    );
    try std.testing.expectEqual(watchdog_limit, secondsOf(cpu_us_max));
    try std.testing.expect(validCharge(maximum_charge));
    try std.testing.expect(!validCharge(maximum_charge + cpu_quantum));
    try std.testing.expect(watchdog(secondsOf(cpu_us_max), 0) >= secondsOf(cpu_us_max));
    try std.testing.expectEqual(watchdog_limit, watchdog(secondsOf(cpu_us_max), 0));
}
