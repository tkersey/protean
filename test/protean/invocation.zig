const std = @import("std");
const kosmos = @import("kosmos");
const data = @import("horos_data");

pub fn prepare(host: *kosmos.Host, a: std.mem.Allocator, image: []const u8) !kosmos.Prepared {
    const lane = @tagName(@import("fixture_lane").realization);
    return kosmos.Diagnostics.prepare(host, a, image, @field(kosmos.Diagnostics.Realization, lane));
}

pub const Outcome = struct {
    arena: std.heap.ArenaAllocator,
    record: data.invocation.Outcome,
    encoded: []const u8,

    pub fn deinit(self: *Outcome) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn invoke(allocator: std.mem.Allocator, input: data.invocation.Input) !Outcome {
    var program = try Program.init(allocator, input.image);
    defer program.deinit();
    const host = program.host;
    const resident = switch (input.instance) {
        .initial_args => |args| try host.start(program.prepared, allocator, args, null).result,
        .state => |state| try host.restore(
            program.prepared,
            allocator,
            state,
            kosmos.packaged_root,
            null,
        ).result,
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const published = try host.publish(
        resident,
        .{ .encoded = arena.allocator() },
        input.control,
        .{ .quantum = input.quantum, .checkpoint = .inline_state },
    ).result;
    const bytes = published.outcome.encoded;
    const outcome = try data.invocation.decode(data.invocation.Outcome, arena.allocator(), bytes);
    return .{ .arena = arena, .record = outcome.value, .encoded = bytes };
}

pub const Program = struct {
    host: *kosmos.Host,
    prepared: kosmos.Prepared,

    pub fn init(a: std.mem.Allocator, image: []const u8) !Program {
        const host = try kosmos.Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
        errdefer destroy(host);
        return .{
            .host = host,
            .prepared = try prepare(host, a, image),
        };
    }
    pub fn deinit(self: *Program) void {
        destroy(self.host);
        self.* = undefined;
    }
    fn destroy(host: *kosmos.Host) void {
        host.destroy() catch |err| {
            std.debug.panic("test program host destruction failed: {s}", .{@errorName(err)});
        };
    }
};

pub const Execution = struct {
    program: *const Program,
    resident: kosmos.Resident,
    arena: std.heap.ArenaAllocator,
    allocator: std.mem.Allocator,
    control: data.invocation.Control = .none,

    pub fn start(program: *const Program, a: std.mem.Allocator, input: []const u8) !Execution {
        return .{
            .program = program,
            .resident = try program.host.start(program.prepared, a, input, null).result,
            .arena = std.heap.ArenaAllocator.init(a),
            .allocator = a,
        };
    }
    pub fn deinit(self: *Execution) void {
        const host = self.program.host;
        const state = host.takeCheckpoint(self.resident, self.allocator, null).result catch |err| {
            std.debug.panic("test execution retirement failed: {s}", .{@errorName(err)});
        };
        self.allocator.free(state.state);
        self.arena.deinit();
        self.* = undefined;
    }
    pub fn run(self: *Execution, quantum: u64) !data.invocation.Outcome {
        const published = try self.program.host.publish(
            self.resident,
            .{ .encoded = self.arena.allocator() },
            self.control,
            .{ .quantum = quantum },
        ).result;
        self.control = .none;
        const outcome = try data.invocation.decode(
            data.invocation.Outcome,
            self.arena.allocator(),
            published.outcome.encoded,
        );
        return outcome.value;
    }
    pub fn resumeYield(self: *Execution) void {
        self.control = .resume_yield;
    }
};
