const std = @import("std");
const contracts = @import("protean_contracts");
const state = @import("state.zig");
const storage = @import("store.zig");
const certification = @import("certification.zig");

const Kind = certification.Kind;
const Code = certification.Code;
const PairState = certification.PairState;
const Exposure = certification.Exposure;
const Witness = certification.Witness;

pub fn collect(
    a: std.mem.Allocator,
    store: *storage.Store,
    task: state.TaskId,
) !state.ArchiveCertification {
    const stages = try @import("tasks/request_stage.zig").parkedStages(a, store, task);
    var fenced: std.ArrayList(state.ArchiveFence) = .empty;
    for (try rows(a, store, .pair)) |row| {
        const value = try PairState.fromRow(a, store, row);
        if (value.fenced == 0) continue;
        try fenced.append(a, .{ .pair = pairOf(value.pair), .witness = witnessOf(value.witness) });
    }
    var exposures: std.ArrayList(state.ArchiveExposure) = .empty;
    for (try rows(a, store, .exposure)) |row| {
        const value = try decode(Exposure, row);
        if (!contracts.eql(value.task, task)) continue;
        try exposures.append(a, .{
            .work = if (value.has_work != 0) value.work else null,
            .pair = pairOf(value.pair),
            .first = value.first,
            .last = value.last,
            .uses = value.uses,
            .unchecked = value.unchecked,
            .inherited = value.inherited,
            .suspect = value.suspect != 0,
            .witness = witnessOf(value.witness),
        });
    }
    return .{
        .hold = try store.certification(a, @backingInt(Kind.policy), &task) != null,
        .stages = .{ .items = stages },
        .fences = .{ .items = try fenced.toOwnedSlice(a) },
        .exposures = .{ .items = try exposures.toOwnedSlice(a) },
    };
}

pub fn admit(
    owner: *certification.Owner,
    task: state.TaskId,
    facts: state.ArchiveCertification,
) !void {
    const store = &owner.namespace.store;
    if (!store.transaction or store.fenced) return error.InvalidState;
    try validate(facts);
    for (facts.exposures.items) |carried| try inherit(owner, task, carried);
    try fence(owner, facts.fences.items);
    if (facts.hold) try owner.adoptHold(task);
}

pub fn fenceView(
    owner: *const certification.Owner,
    carried: []const state.ArchiveFence,
) !certification.FenceView {
    if (carried.len == 0) return .{};
    const view = try certification.FenceView.init(owner);
    errdefer view.deinit();
    for (carried) |sent| try view.add(codeOf(sent.pair).toPair());
    return view;
}

pub fn fence(owner: *certification.Owner, carried: []const state.ArchiveFence) !void {
    const notice = try owner.allocator.alloc(certification.Owner.Notice, carried.len);
    defer owner.allocator.free(notice);
    for (carried, notice) |sent, *item|
        item.* = .{ .pair = codeOf(sent.pair).toPair(), .witness = witnessFrom(sent.witness) };
    try owner.admitFences(notice);
}

pub fn fences(a: std.mem.Allocator, owner: *certification.Owner) ![]state.ArchiveFence {
    const known = try owner.fences(a);
    defer a.free(known);
    const list = try a.alloc(state.ArchiveFence, known.len);
    for (known, list) |value, *item|
        item.* = .{ .pair = pairOf(value.pair), .witness = witnessOf(value.witness) };
    return list;
}

fn validate(facts: state.ArchiveCertification) !void {
    const exposures = facts.exposures.items;
    for (exposures, 0..) |carried, index| {
        if (carried.inherited > carried.unchecked or carried.unchecked > carried.uses)
            return error.InvalidArchive;
        if (carried.unchecked != 0 and carried.first > carried.last) return error.InvalidArchive;
        for (exposures[0..index]) |prior| if (contracts.eql(prior.work, carried.work) and
            contracts.eql(prior.pair, carried.pair)) return error.InvalidArchive;
    }
}

fn inherit(owner: *certification.Owner, task: state.TaskId, carried: state.ArchiveExposure) !void {
    const code = codeOf(carried.pair);
    const subject: certification.Subject = .{ .task = task, .work = carried.work };
    var value: Exposure = (try owner.exposure(subject, code.toPair())) orelse
        .{
            .task = task,
            .has_work = @intFromBool(carried.work != null),
            .work = carried.work orelse @splat(0),
            .pair = code,
        };
    if (carried.unchecked != 0)
        value.first = if (value.unchecked == 0) carried.first else @min(value.first, carried.first);
    value.last = @max(value.last, carried.last);
    value.uses +|= carried.uses;
    value.unchecked +|= carried.unchecked;
    value.inherited +|= carried.unchecked;
    if (carried.suspect and value.suspect == 0) {
        value.suspect = 1;
        value.witness = witnessFrom(carried.witness);
    }
    try owner.putExposure(subject, code.toPair(), value);
}

fn rows(a: std.mem.Allocator, store: *storage.Store, kind: Kind) ![]const []u8 {
    return store.certifications(a, @backingInt(kind));
}

fn decode(comptime T: type, bytes: []const u8) !T {
    if (bytes.len != @sizeOf(T)) return error.CorruptState;
    return std.mem.bytesToValue(T, bytes);
}

fn pairOf(code: Code) state.ArchivePair {
    return .{ .artifact = code.artifact, .compiler = code.compiler, .code = code.code };
}

fn codeOf(pair: state.ArchivePair) Code {
    return .{ .artifact = pair.artifact, .compiler = pair.compiler, .code = pair.code };
}

fn witnessOf(value: Witness) state.ArchiveWitness {
    return .{
        .issuer = value.issuer,
        .sequence = value.sequence,
        .step = value.step,
        .field = value.field,
    };
}

fn witnessFrom(value: state.ArchiveWitness) Witness {
    return .{
        .issuer = value.issuer,
        .sequence = value.sequence,
        .step = value.step,
        .field = value.field,
    };
}
