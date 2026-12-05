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
pub const maximum_charge = std.math.maxInt(u64) / cpu_quantum * cpu_quantum;
pub const cpu_us_max = maximum_charge / std.time.ns_per_us;
pub const watchdog_factor: u64 = 4;
const watchdog_limit: u64 = 100_000_000;

pub fn validCharge(ns: u64) bool {
    return ns >= minimum_charge and ns % cpu_quantum == 0;
}

pub const Input = struct {
    key: C.Key,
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
pub const Output = union(enum) {
    verdict: C.Verdict,
    cursor: Cursor,
    retry: enum { operational, exhausted, hung },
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

fn receive(fd: c_int, bytes: []u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = c.read(fd, bytes[offset..].ptr, bytes.len - offset);
        if (count < 0 and std.c.errno(count) == .INTR) continue;
        if (count <= 0) return error.WorkerDisconnected;
        offset += @intCast(count);
    }
}

fn send(fd: c_int, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = c.protean_replay_send(fd, bytes[offset..].ptr, bytes.len - offset);
        if (count < 0 and std.c.errno(count) == .INTR) continue;
        if (count <= 0) return error.WorkerDisconnected;
        offset += @intCast(count);
    }
}

fn recvAllocated(a: std.mem.Allocator, fd: c_int, size: u64) ![]u8 {
    const bytes = try a.alloc(u8, std.math.cast(usize, size) orelse return error.Overflow);
    errdefer a.free(bytes);
    try receive(fd, bytes);
    return bytes;
}

fn transmit(fd: c_int, input: Input) !void {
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
    try send(fd, std.mem.asBytes(&header));
    if (comptime replay_seam.enabled) {
        const measure: u64 = @intFromBool(input.measure);
        try send(fd, std.mem.asBytes(&measure));
    }
    for ([4][]const u8{ input.runtime, input.image, input.record, input.cursor }) |part|
        try send(fd, part);
}

fn response(a: std.mem.Allocator, fd: c_int) !Output {
    var sizes: Response = undefined;
    try receive(fd, std.mem.asBytes(&sizes));
    if (sizes.cursor_bytes > 0) {
        if (sizes.verdict_bytes != 0) return error.InvalidResponse;
        const bytes = try recvAllocated(a, fd, sizes.cursor_bytes);
        const digest = @import("protean_content").digest(bytes);
        return .{ .cursor = .{ .bytes = bytes, .digest = digest } };
    }
    if (sizes.verdict_bytes == 0) return error.InvalidResponse;
    const bytes = try recvAllocated(a, fd, sizes.verdict_bytes);
    defer a.free(bytes);
    var parsed = try std.json.parseFromSlice(C.Verdict, a, bytes, .{});
    defer parsed.deinit();
    return .{ .verdict = parsed.value };
}

fn trailer(a: std.mem.Allocator, fd: c_int) !?[]u8 {
    if (comptime !replay_seam.enabled) return null;
    var size: u64 = undefined;
    try receive(fd, std.mem.asBytes(&size));
    if (size == 0) return null;
    return try recvAllocated(a, fd, size);
}

pub fn run(a: std.mem.Allocator, input: Input, cpu_us: u64, stalls: u64) !Finished {
    std.debug.assert(cpu_us > 0 and cpu_us <= cpu_us_max);
    var child: c.struct_protean_replay_child = undefined;
    if (c.protean_replay_launch(cpu_us, watchdog(secondsOf(cpu_us), stalls), &child) != 0)
        return error.WorkerUnavailable;
    var measured: ?[]u8 = null;
    var output: Output = output: {
        transmit(child.channel, input) catch break :output .{ .retry = .operational };
        const answered = response(a, child.channel) catch break :output .{ .retry = .operational };
        measured = trailer(a, child.channel) catch {
            if (answered == .cursor) a.free(answered.cursor.bytes);
            break :output .{ .retry = .operational };
        };
        break :output answered;
    };
    _ = c.close(child.channel);
    var cost: u64 = 0;
    const status = c.protean_replay_wait(child.pid, &cost);
    if (status != 0) {
        if (output == .cursor) a.free(output.cursor.bytes);
        if (measured) |bytes| a.free(bytes);
        measured = null;
        const spent = status == 1 and child.restricted == 0 and
            cost >= cpu_us * std.time.ns_per_us / 2;
        output = .{ .retry = if (status == 3) .hung else if (spent) .exhausted else .operational };
    }
    return .{
        .output = output,
        .child_cpu = if (status >= 0) cost else null,
        .measured = measured,
    };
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
    try receive(0, std.mem.asBytes(&header));
    var measure: u64 = 0;
    if (comptime replay_seam.enabled) try receive(0, std.mem.asBytes(&measure));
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
    for (&parts, header.sizes) |*part, size| part.* = try recvAllocated(a, 0, size);
    const host = try C.createHost(a, .{
        .prepared = 1,
        .runtime = 1,
        .resident = 0,
    }, 1);
    const key: C.Key = .{ .issuer = header.issuer, .sequence = header.sequence };
    const runtime = host.admitRuntime(a, parts[0], header.artifact) catch |err|
        return settle(a, key, err, .origin);
    const prepared = host.prepareWithRuntime(a, parts[1], runtime, .{}) catch |err|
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
    try send(0, std.mem.asBytes(&reply));
    try send(0, cursor);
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
    if (@import("certification.zig").deferrable(err)) return err;
    return sendVerdict(a, .{ .incomplete = .{ .key = key, .reason = reason } }, null);
}

fn sendVerdict(a: std.mem.Allocator, verdict: C.Verdict, measured: ?Measured) !void {
    const bytes = try std.json.Stringify.valueAlloc(a, verdict, .{});
    defer a.free(bytes);
    const reply: Response = .{ .cursor_bytes = 0, .verdict_bytes = bytes.len };
    try send(0, std.mem.asBytes(&reply));
    try send(0, bytes);
    try sendTrailer(a, measured);
}

fn sendTrailer(a: std.mem.Allocator, measured: ?Measured) !void {
    if (comptime !replay_seam.enabled) return;
    const slice = measured orelse {
        const empty: u64 = 0;
        return send(0, std.mem.asBytes(&empty));
    };
    const bytes = try std.json.Stringify.valueAlloc(a, slice, .{});
    defer a.free(bytes);
    const size: u64 = bytes.len;
    try send(0, std.mem.asBytes(&size));
    try send(0, bytes);
}

export fn protean_replay_worker() callconv(.c) c_int {
    worker() catch return 1;
    return 0;
}
