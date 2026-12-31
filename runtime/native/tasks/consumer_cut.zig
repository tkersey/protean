const std = @import("std");
const contracts = @import("protean_contracts");
const state = @import("../state.zig");
const storage = @import("../store.zig");
const json = @import("../json.zig");

fn record(
    db: *storage.Store,
    a: std.mem.Allocator,
    comptime kind: []const u8,
    id: state.Digest,
    task_id: state.TaskId,
) !contracts.Decoded(storage.Record(kind)) {
    const bytes = try db.recordBytes(a, kind, id, task_id) orelse return error.CorruptState;
    defer a.free(bytes);
    return contracts.decodeOwned(storage.Record(kind), a, bytes);
}

pub fn controllerEpochAt(
    db: *storage.Store,
    a: std.mem.Allocator,
    parent: state.Task,
    watermark: u64,
) !u64 {
    if (watermark > parent.event_high) return error.InvalidArchive;
    var epoch: u64 = 0;
    var rows = try db.database.prepare(
        "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
            "ERE e.task=? AND e.seq<=? ORDER BY e.seq",
        &.{ .{ .blob = &parent.id }, .{
            .integer = std.math.cast(i64, watermark) orelse return error.InvalidArchive,
        } },
    );
    defer rows.deinit();
    while (try rows.step() == .row) {
        var event_value = try contracts.decodeOwned(state.Event, a, try rows.bytes(0));
        defer event_value.deinit();
        const saved_event = event_value.value;
        if (saved_event.kind != .controller and saved_event.kind != .imported) continue;
        var parsed = try json.parse(a, saved_event.data.bytes, .{});
        defer parsed.deinit();
        if (saved_event.kind == .controller) {
            const next = try json.decimal(u64, json.get(parsed.value, "epoch") orelse
                return error.InvalidArchive);
            if (next != (std.math.add(u64, epoch, 1) catch return error.InvalidArchive))
                return error.InvalidArchive;
            epoch = next;
        } else {
            epoch = try importedControllerEpoch(db, a, parent.id, parsed.value, epoch);
        }
    }
    return epoch;
}
fn importedControllerEpoch(
    db: *storage.Store,
    a: std.mem.Allocator,
    task_id: state.TaskId,
    event_data: json.Value,
    epoch: u64,
) !u64 {
    var id: state.Digest = undefined;
    _ = std.fmt.hexToBytes(&id, try json.text(json.get(event_data, "archive_sha256") orelse
        return error.InvalidArchive)) catch return error.InvalidArchive;
    var origin = try record(db, a, "origin", id, task_id);
    defer origin.deinit();
    if (origin.value.transfer) |transfer| {
        const p = @import("../placement.zig");
        var succession =
            try record(db, a, "placement_succession", transfer, task_id);
        defer succession.deinit();
        const intent = succession.value.offer.value.intent;
        try p.matchDecision(a, succession.value.offer.value, succession.value.decision);
        if (succession.value.decision.value.verdict != .accepted or
            !contracts.eql(intent.subject.task, task_id)) return error.InvalidArchive;
        if (intent.subject.work == null) {
            if (intent.epoch != epoch) return error.InvalidArchive;
            return succession.value.decision.value.epoch;
        }
    }

    return epoch;
}

pub fn controllerNextMessageAt(
    db: *storage.Store,
    a: std.mem.Allocator,
    parent: state.Task,
    event_cut: u64,
) !u64 {
    if (event_cut == 0 or event_cut > parent.event_high) return error.InvalidArchive;
    var next_message: u64 = 1;
    var events = try db.database.prepare(
        "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
            "ERE e.task=? AND e.seq<=?",
        &.{ .{ .blob = &parent.id }, .{
            .integer = std.math.cast(i64, event_cut) orelse return error.InvalidArchive,
        } },
    );
    defer events.deinit();
    while (try events.step() == .row) {
        var saved = try contracts.decodeOwned(state.Event, a, try events.bytes(0));
        defer saved.deinit();
        if (saved.value.kind == .message_queued) next_message =
            try std.math.add(u64, next_message, 1);
    }
    return next_message;
}
