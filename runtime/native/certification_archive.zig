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
    publication: ?certification.Job,
) !state.ArchiveCertification {
    const parked = try @import("tasks/request_stage.zig").parkedStages(a, store, task);
    var fenced: std.ArrayList(state.ArchiveFence) = .empty;
    for (try store.certifications(a, @backingInt(Kind.pair))) |row| {
        const value = try PairState.fromRow(row);
        if (value.fenced == 0) continue;
        try fenced.append(a, .{ .pair = pairOf(value.pair), .witness = witnessOf(value.witness) });
    }
    var exposures: std.ArrayList(state.ArchiveExposure) = .empty;
    var stored = try certification.Owner.storedExposures(a, store, task);
    defer stored.deinit(a);
    for (stored.items) |value| {
        const projected = try certification.Owner.project(store, value, publication);
        try exposures.append(a, .{
            .work = if (value.has_work != 0) value.work else null,
            .pair = pairOf(value.pair),
            .uses = value.uses,
            .fixed = projected.fixed,
            .replay = projected.replay,
            .shared = projected.shared,
            .suspect = value.suspect != 0,
            .witness = witnessOf(value.witness),
        });
    }
    const facts: state.ArchiveCertification = .{
        .hold = try store.certification(a, @backingInt(Kind.policy), &task) != null,
        .stages = .{ .items = parked },
        .fences = .{ .items = try fenced.toOwnedSlice(a) },
        .exposures = .{ .items = try exposures.toOwnedSlice(a) },
        .drops = .{ .items = try certification.Owner.archiveDrops(a, store, task) },
    };
    if (!facts.stagesHeld()) return error.UnsettledOccurrence;
    try matchPublication(facts, publication);
    return facts;
}

pub fn admitTransfer(
    owner: *certification.Owner,
    task: state.TaskId,
    facts: state.ArchiveCertification,
    grant: ?Grant,
    placed: bool,
) !void {
    const store = &owner.namespace.store;
    if (!store.transaction or store.fenced) return error.InvalidState;
    try validateDrops(facts.drops.items);
    const job = if (grant) |g| g.publication() else null;
    if (job) |active| if (!contracts.eql(active.task, task)) return error.InvalidTransfer;
    const active = if (placed) job else null;
    for (facts.drops.items) |drop| try owner.restoreDrop(task, drop);
    var root = false;
    for (facts.exposures.items) |row| {
        var carried = row;
        if (row.replay) |entry| {
            if (row.work == null) root = true;
            if (!placed) {
                carried.fixed.add(entry.revision);
                if (root and row.work != null) carried.shared +|= 1;
            }
        }
        try inherit(owner, task, carried, if (row.replay != null) active else null);
    }
    try fence(owner, facts.fences.items);
    if (facts.hold) try owner.adoptHold(task);
}

const CompilerExchange = struct {
    const builtin = @import("builtin");
    writer: state.Digest,
    ahead_writer: state.Digest,
    ahead_reader: state.Digest,

    const reader = @import("compiler_local").digest;

    fn init(writer: state.Digest) ?CompilerExchange {
        if (contracts.eql(writer, reader)) return null;
        return .{
            .writer = writer,
            .ahead_writer = ahead(writer),
            .ahead_reader = ahead(reader),
        };
    }

    fn ahead(tier: state.Digest) state.Digest {
        var hash = @import("protean_content").Sha256.init(.{});
        for ([_][]const u8{
            "kosmos.base-compiler/2",
            &tier,
            "A",
            builtin.zig_version_string,
            @tagName(builtin.mode),
        }) |field| {
            var len: [8]u8 = undefined;
            std.mem.writeInt(u64, &len, field.len, .little);
            hash.update(&len);
            hash.update(field);
        }
        return hash.finalResult();
    }

    fn translate(self: *const CompilerExchange, compiler: state.Digest) state.Digest {
        if (contracts.eql(compiler, self.writer)) return reader;
        if (contracts.eql(compiler, reader)) return self.writer;
        if (contracts.eql(compiler, self.ahead_writer)) return self.ahead_reader;
        if (contracts.eql(compiler, self.ahead_reader)) return self.ahead_writer;
        return compiler;
    }
};

const RecordedView = struct {
    host: certification.FenceView = .{},
    exchange: ?CompilerExchange = null,

    fn local(self: *const RecordedView, pair: certification.Pair) certification.Pair {
        const exchange = self.exchange orelse return pair;
        var mapped = pair;
        mapped.compiler = exchange.translate(pair.compiler);
        return mapped;
    }
};

pub const ReplayFences = struct {
    allocator: std.mem.Allocator,
    owner: *certification.Owner,
    hold: ?bool = null,
    carried: ?[]const state.ArchiveFence = null,
    recording: ?state.Reference = null,
    stored: ?[]state.ArchiveFence = null,
    current: ?Target = null,
    views: std.EnumArray(Target, ?RecordedView) = .initFill(null),

    const Target = enum {
        local,
        macos,
        linux,

        fn digest(self: Target) state.Digest {
            return switch (self) {
                .local => @import("compiler_local").digest,
                .macos => @import("compiler_macos").digest,
                .linux => @import("compiler_linux").digest,
            };
        }

        fn parse(target: []const u8) !Target {
            var parts = std.mem.splitScalar(u8, target, '-');
            const arch = parts.next() orelse return error.InvalidArchive;
            const system = parts.next() orelse return error.InvalidArchive;
            const abi = parts.next() orelse return error.InvalidArchive;
            if (parts.next() != null) return error.InvalidArchive;
            var os = std.mem.splitScalar(u8, system, '.');
            const tag = os.first();
            if (std.mem.eql(u8, arch, "aarch64") and std.mem.eql(u8, tag, "macos") and
                std.mem.eql(u8, abi, "none")) return .macos;
            if (std.mem.eql(u8, arch, "x86_64") and std.mem.eql(u8, tag, "linux") and
                std.mem.eql(u8, abi, "musl")) return .linux;
            return error.InvalidArchive;
        }
    };

    pub fn deinit(self: *ReplayFences) void {
        for (&self.views.values) |*item| if (item.*) |*view| view.host.deinit();
        if (self.stored) |rows_value| self.allocator.free(rows_value);
    }

    pub fn select(self: *ReplayFences, build: ?state.Reference) void {
        self.recording = build;
        self.current = null;
    }

    fn targetOf(self: *ReplayFences, reference: state.Reference) !Target {
        const json = @import("json.zig");
        const a = self.allocator;
        const bytes = try self.owner.namespace.store.object(a, reference, null);
        defer a.free(bytes);
        var build = try json.parseAsset(a, bytes, bytes.len);
        defer build.deinit();
        const target = json.get(build.value, "target") orelse return .local;
        return Target.parse(json.text(target) catch return error.InvalidArchive);
    }

    fn viewOf(self: *ReplayFences, target: Target) !RecordedView {
        const carried = self.carried orelse blk: {
            if (self.stored == null) self.stored = try fences(self.allocator, self.owner);
            break :blk self.stored.?;
        };
        if (carried.len == 0) return .{};
        const view: RecordedView = .{
            .host = try certification.FenceView.init(self.owner),
            .exchange = CompilerExchange.init(target.digest()),
        };
        errdefer view.host.deinit();
        for (carried) |sent| try view.host.add(view.local(codeOf(sent.pair).toPair()));
        return view;
    }

    pub fn fenced(self: *ReplayFences, pair: certification.Pair) !bool {
        const reference = self.recording orelse return self.owner.fenced(pair);
        if (self.current == null) self.current = try self.targetOf(reference);
        const target = self.current.?;
        const slot = self.views.getPtr(target);
        if (slot.* == null) slot.* = try self.viewOf(target);
        const view = &slot.*.?;
        return view.host.fenced(view.local(pair));
    }
};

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

fn orderedKey(row: state.ArchiveExposure) [129]u8 {
    return [1]u8{@intFromBool(row.work != null)} ++
        (row.work orelse @as(state.Digest, @splat(0))) ++
        row.pair.artifact ++ row.pair.compiler ++ row.pair.code;
}

fn rootFor(
    rows: []const state.ArchiveExposure,
    child: state.ArchiveExposure,
) !state.ArchiveExposure {
    var needle = child;
    needle.work = null;
    const key = orderedKey(needle);
    var low: usize = 0;
    var high = rows.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        switch (std.mem.order(u8, &orderedKey(rows[mid]), &key)) {
            .lt => low = mid + 1,
            .eq => return rows[mid],
            .gt => high = mid,
        }
    }
    return error.InvalidArchive;
}

fn validateDrops(drops: []const state.ArchiveDrop) error{InvalidArchive}!void {
    const Address = certification.request_stage.Address;
    var previous: ?Address = null;
    for (drops) |drop| {
        const id = Address.of(.{ .task = @splat(0), .child = drop.child });
        if (previous) |prior| {
            if (std.mem.order(u8, prior.slice(), id.slice()) != .lt) return error.InvalidArchive;
        }
        const report = drop.report.dropped orelse return error.InvalidArchive;
        if (!drop.scope.scoped or report.key.issuer == 0 or report.key.empty())
            return error.InvalidArchive;
        switch (drop.report.reason) {
            .evidence_unavailable, .unpaired_drop => {},
            .no_program_slot, .key_lease_unavailable => return error.InvalidArchive,
        }
        previous = id;
    }
}

pub fn validate(facts: state.ArchiveCertification) error{InvalidArchive}!void {
    if (!facts.stagesHeld()) return error.InvalidArchive;
    try validateDrops(facts.drops.items);
    const rows = facts.exposures.items;
    for (rows, 0..) |row, i| {
        if (i != 0 and std.mem.order(u8, &orderedKey(rows[i - 1]), &orderedKey(row)) != .lt)
            return error.InvalidArchive;
        const fixed = row.fixed;
        if (fixed.count +| @as(u64, @intFromBool(row.replay != null)) > row.uses or
            fixed.first > fixed.last or (fixed.count == 0 and fixed.last != 0))
            return error.InvalidArchive;
        if (row.shared == 0) continue;
        if (row.work == null) return error.InvalidArchive;
        const root = try rootFor(rows[0..i], row);
        const ranges = [_]certification.Unchecked{ fixed, root.fixed };
        for (ranges, 0..) |range, j| {
            const other = ranges[1 - j];
            if (row.shared > range.count or range.first > other.last) return error.InvalidArchive;
            if (row.shared == range.count and row.shared != std.math.maxInt(u64) and
                (range.first < other.first or range.last > other.last))
                return error.InvalidArchive;
        }
    }
}

pub fn validateReplay(facts: state.ArchiveCertification, grant: ?Grant) !void {
    return matchPublication(facts, if (grant) |g| g.publication() else null);
}

fn matchPublication(facts: state.ArchiveCertification, publication: ?certification.Job) !void {
    var original = false;
    var root = false;
    var copies: usize = 0;
    for (facts.exposures.items) |row| {
        const entry = row.replay orelse continue;
        const job = publication orelse return error.InvalidTransfer;
        if (!contracts.eql(entry.key, job.key) or entry.revision != job.revision or
            !contracts.eql(job.pair, codeOf(row.pair))) return error.InvalidTransfer;
        if (contracts.eql(row.work, job.subject().work)) original = true;
        if (row.work == null) root = true;
        copies += 1;
    }
    if (original != (publication != null) or (copies > 1 and !root)) return error.InvalidTransfer;
}

fn inherit(
    owner: *certification.Owner,
    task: state.TaskId,
    carried: state.ArchiveExposure,
    active: ?certification.Job,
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
    value.shared +|= carried.shared;
    try owner.inheritExposure(subject, code.toPair(), &value, carried.fixed, active);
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
