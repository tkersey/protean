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
const Grant = @import("adaptive_transfer.zig").Grant;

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
    var overlaps: std.ArrayList(state.ArchiveOverlap) = .empty;
    var stored = try certification.Owner.storedExposures(a, store, task);
    defer stored.deinit(a);
    for (stored.items) |value| {
        const count = try certification.Owner.archiveOverlap(store, value);
        if (count != 0) try overlaps.append(a, .{ .pair = pairOf(value.pair), .count = count });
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
        .overlaps = .{ .items = try overlaps.toOwnedSlice(a) },
    };
}

pub fn admitTransfer(
    owner: *certification.Owner,
    task: state.TaskId,
    facts: state.ArchiveCertification,
    grant: ?Grant,
) !void {
    const store = &owner.namespace.store;
    if (!store.transaction or store.fenced) return error.InvalidState;
    try validate(facts);
    var copies = try replayCopies(owner, grant);
    defer if (copies) |*decoded| decoded.deinit();
    const links = if (copies) |held| held.value.items else &.{};
    var matched: usize = 0;
    for (facts.exposures.items) |carried| {
        const replay = try adoption(task, carried, grant, links);
        try inherit(owner, task, carried, replay);
        if (replay != null) matched += 1;
    }
    if (grant) |g| if (g.remaining != null or g.links != null) {
        if (matched == 0 or matched - 1 != links.len) return error.InvalidTransfer;
    };
    for (facts.overlaps.items, 0..) |shared, index| {
        for (facts.overlaps.items[0..index]) |other| {
            if (contracts.eql(other.pair, shared.pair)) return error.InvalidArchive;
        }
        const common = try commonFixed(task, facts, shared, grant, links);
        try owner.inheritOverlap(task, codeOf(shared.pair), common);
    }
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
    if (!facts.hold and facts.stages.items.len != 0) return error.InvalidArchive;
    const exposures = facts.exposures.items;
    for (exposures, 0..) |carried, index| {
        if (carried.inherited > carried.unchecked or carried.unchecked > carried.uses)
            return error.InvalidArchive;
        if (carried.unchecked != 0 and carried.first > carried.last) return error.InvalidArchive;
        for (exposures[0..index]) |prior| if (contracts.eql(prior.work, carried.work) and
            contracts.eql(prior.pair, carried.pair)) return error.InvalidArchive;
    }
}

const Adoption = struct { job: certification.Job, rest: certification.Unchecked };

fn replayCopies(
    owner: *certification.Owner,
    grant: ?Grant,
) !?contracts.Decoded(certification.ExposureLinks) {
    const g = grant orelse return null;
    const ref = g.links orelse return null;
    const a = owner.allocator;
    const bytes = try owner.namespace.store.object(a, ref, null);
    defer a.free(bytes);
    var decoded = try contracts.decodeOwned(certification.ExposureLinks, a, bytes);
    errdefer decoded.deinit();
    if (decoded.value.items.len == 0) return error.InvalidTransfer;
    return decoded;
}

fn adoption(
    task: state.TaskId,
    carried: state.ArchiveExposure,
    grant: ?Grant,
    links: []const certification.ExposureLink,
) !?Adoption {
    const g = grant orelse return null;
    const job = (g.selected orelse return null).job;
    if (job.outcome != .publication or !contracts.eql(job.task, task) or
        !contracts.eql(job.pair, codeOf(carried.pair))) return null;
    const rest = if (contracts.eql(job.subject().work, carried.work))
        g.remaining orelse certification.Unchecked{}
    else for (links) |link| {
        if (contracts.eql(link.work, carried.work)) break link.rest;
    } else return null;
    var combined = rest;
    combined.add(job.revision);
    if (combined.count != carried.unchecked or combined.first != carried.first or
        combined.last != carried.last)
    {
        if (g.remaining == null and g.links == null) return null;
        return error.InvalidTransfer;
    }
    if (g.links != null and (rest.first > rest.last or carried.inherited > rest.count or
        (rest.count == 0 and rest.last != 0))) return error.InvalidTransfer;
    return .{ .job = job, .rest = rest };
}

fn commonFixed(
    task: state.TaskId,
    facts: state.ArchiveCertification,
    shared: state.ArchiveOverlap,
    grant: ?Grant,
    links: []const certification.ExposureLink,
) !u64 {
    if (shared.count == 0) return error.InvalidArchive;
    var both = true;
    var ranges: [2]certification.Unchecked = undefined;
    for ([_]?state.Digest{ null, @splat(0) }, &ranges) |work, *range| {
        for (facts.exposures.items) |row| {
            if (!contracts.eql(work, row.work) or !contracts.eql(row.pair, shared.pair)) continue;
            if (try adoption(task, row, grant, links)) |replay| {
                range.* = replay.rest;
            } else {
                both = false;
                range.* = .{ .count = row.unchecked, .first = row.first, .last = row.last };
            }
            break;
        } else return error.InvalidArchive;
    }
    const fixed = shared.count - @intFromBool(both);
    if (fixed == 0) return 0;
    for (ranges, 0..) |row, i| {
        const other = ranges[1 - i];
        if (fixed > row.count or row.first > other.last) return error.InvalidArchive;
        if (fixed == row.count and (row.first < other.first or row.last > other.last))
            return error.InvalidArchive;
    }
    return fixed;
}

fn inherit(
    owner: *certification.Owner,
    task: state.TaskId,
    carried: state.ArchiveExposure,
    replay: ?Adoption,
) !void {
    const code = codeOf(carried.pair);
    const subject: certification.Subject = .{ .task = task, .work = carried.work };
    var value: Exposure = (try owner.exposure(subject, code.toPair())) orelse
        .{
            .task = task,
            .has_work = @intFromBool(carried.work != null),
            .work = carried.work orelse @splat(0),
            .pair = code,
        };
    value.uses +|= carried.uses;
    if (carried.suspect and value.suspect == 0) {
        value.suspect = 1;
        value.witness = witnessFrom(carried.witness);
    }
    const rest: certification.Unchecked = if (replay) |r| r.rest else .{
        .count = carried.unchecked,
        .first = carried.first,
        .last = carried.last,
    };
    const active = if (replay) |r| r.job else null;
    try owner.inheritExposure(subject, code.toPair(), &value, rest, active);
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
