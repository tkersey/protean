//! Typed client projection of the durable owner. It owns no evaluator policy.
const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("state.zig");
const turn_verdict = @import("tasks/turn_verdict.zig");
const tasks = @import("tasks.zig");
const json = @import("json.zig");
const values = @import("values.zig");
const protocol = @import("protocol.zig");
const discovery = @import("discovery.zig");

pub fn identifier(comptime length: usize, value: json.Value) ![length]u8 {
    const text = try json.text(value);
    if (text.len != length * 2) return error.InvalidParams;
    var result: [length]u8 = undefined;
    _ = std.fmt.hexToBytes(&result, text) catch return error.InvalidParams;
    return result;
}
fn hexadecimal(a: std.mem.Allocator, bytes: anytype) !json.Value {
    return json.string(try a.dupe(u8, &std.fmt.bytesToHex(bytes, .lower)));
}
pub const refusalJson = turn_verdict.refusalJson;

fn counter(a: std.mem.Allocator, value: u64) !json.Value {
    return json.string(try std.fmt.allocPrint(a, "{d}", .{value}));
}
fn reference(
    a: std.mem.Allocator,
    id: [32]u8,
    ref: state.Reference,
    schema_id: []const u8,
) !json.Value {
    var artifact = json.object();
    try json.put(a, &artifact, "artifact_id", try hexadecimal(a, id));
    try json.put(a, &artifact, "sha256", try hexadecimal(a, ref.digest));
    try json.put(a, &artifact, "bytes", try counter(a, ref.bytes));
    try json.put(a, &artifact, "media_type", json.string("application/json"));
    try json.put(a, &artifact, "schema_id", json.string(try a.dupe(u8, schema_id)));
    try json.put(a, &artifact, "retention", json.string("state-namespace"));
    return artifact;
}
fn field(value: json.Value, key: []const u8) !json.Value {
    return json.get(value, key) orelse error.InvalidParams;
}
fn operationId(value: json.Value) ![]const u8 {
    const id = try json.text(try field(value, "client_operation_id"));
    if (id.len == 0 or id.len > 128) return error.InvalidParams;
    return id;
}
fn typed(comptime T: type, a: std.mem.Allocator, object: json.Value, schema_id: []const u8) !T {
    try protocol.closed(object, .{ .required = &.{ "schema_id", "value" } });
    if (!std.mem.eql(
        u8,
        try json.text(try field(object, "schema_id")),
        schema_id,
    )) return error.InvalidParams;
    const value = try field(object, "value");
    try inlineValue(a, value);
    return values.fromJson(T, a, value);
}
fn inlineValue(a: std.mem.Allocator, value: json.Value) !void {
    const encoded = try json.canonical(a, value);
    defer a.free(encoded);
    if (encoded.len > (protocol.Limits{}).inline_bytes) return error.Capacity;
}

pub const Subscription = struct {
    id: [16]u8,
    task: state.TaskId,
    after: u64,
    history_generation: u64 = 0,
};

fn repairHint(blocker: ?state.Blocker) ?[]const u8 {
    return switch (blocker orelse return null) {
        .chatgpt_sign_in_required => "Sign in using siwc login --app protean --account LABEL.",
        .chatgpt_plan_usage_disabled => "Identity is retained but plan inference is disabled. " ++
            "Enable it using siwc login --app protean --account LABEL --enable-plan.",
        else => null,
    };
}

pub fn acknowledgesAdmission(method: protocol.Method) bool {
    return switch (method) {
        .@"task.submit",
        .@"task.cancel",
        .@"task.message",
        .@"task.respond",
        .@"task.resume",
        .@"task.adopt",
        .@"task.dispose",
        .@"task.reconcile",
        => true,
        else => false,
    };
}

pub fn Client(comptime Types: type) type {
    return struct {
        const Self = @This();
        service: *tasks.Service(Types),
        subscriptions: [16]?Subscription = @splat(null),
        subscription_counter: u64 = 0,
        subscription_nonce: [8]u8 = undefined,
        batch: bool = false,

        fn snapshot(self: *Self, a: std.mem.Allocator, id: state.TaskId) !json.Value {
            return self.subjectSnapshot(a, id, null, null);
        }

        fn subjectSnapshot(
            self: *Self,
            a: std.mem.Allocator,
            id: state.TaskId,
            residual: ?state.Digest,
            work: ?state.Digest,
        ) !json.Value {
            var decoded = try self.service.task(a, id);
            defer decoded.deinit();
            const task = decoded.value;
            var result = try self.snapshotMetadata(a, id, task);
            try self.snapshotQuestion(a, id, residual, &result);
            try self.snapshotMessages(a, id, task, &result);
            try self.snapshotRecovery(a, id, residual, work, &result);
            return result;
        }
        fn snapshotMetadata(
            self: *Self,
            a: std.mem.Allocator,
            id: state.TaskId,
            task: state.Task,
        ) !json.Value {
            var result = json.object();
            try json.put(a, &result, "degraded_durability", .{
                .bool = self.service.namespace.degradedDurability(),
            });
            try json.put(a, &result, "task_id", try hexadecimal(a, id));
            try json.put(
                a,
                &result,
                "application_id",
                json.string(try a.dupe(u8, task.application_id.bytes)),
            );
            try json.put(
                a,
                &result,
                "profile_id",
                json.string(try a.dupe(u8, task.profile_id.bytes)),
            );
            try json.put(a, &result, "profile_digest", try hexadecimal(a, task.profile.digest));
            try json.put(
                a,
                &result,
                "status",
                json.string(@tagName(try self.service.status(a, task))),
            );
            try json.put(a, &result, "revision", try counter(a, task.revision));
            try json.put(a, &result, "controller_epoch", try counter(a, task.controller_epoch));
            try json.put(a, &result, "inference_observation", try inferenceObservation(a, task));
            try json.put(
                a,
                &result,
                "controller_handoff",
                if (task.controller_interaction) |handoff| try hexadecimal(a, handoff) else .null,
            );
            try json.put(a, &result, "result_available", .{ .bool = task.terminal() });
            try json.put(a, &result, "associated_work_disposed", .{
                .bool = try self.service.associatedWorkDisposed(a, id),
            });
            try json.put(a, &result, "earliest_available_seq", try counter(a, task.event_floor));
            try json.put(a, &result, "high_water_seq", try counter(a, task.event_high));
            try json.put(
                a,
                &result,
                "blocker",
                if (task.blocker) |blocker| json.string(@tagName(blocker)) else .null,
            );
            if (repairHint(task.blocker)) |hint|
                try json.put(a, &result, "repair_hint", json.string(hint));
            if (task.blocker == .publication_refused) if (try self.cutRefusal(a, task)) |held|
                try json.put(a, &result, "refusal", held);
            try json.put(
                a,
                &result,
                "cancellation",
                if (task.cancellation) |reason| json.string(
                    try a.dupe(u8, reason.bytes),
                ) else .null,
            );
            return result;
        }
        fn inferenceObservation(a: std.mem.Allocator, task: state.Task) !json.Value {
            var result = json.object();
            try json.put(a, &result, "admitted_attempts", try counter(a, task.inference_attempts));
            try json.put(a, &result, "request_bytes", try counter(a, task.inference_request_bytes));
            try json.put(
                a,
                &result,
                "known_output_tokens",
                try counter(a, task.inference_output_tokens),
            );
            return result;
        }
        fn snapshotMessages(
            self: *Self,
            a: std.mem.Allocator,
            id: state.TaskId,
            task: state.Task,
            result: *json.Value,
        ) !void {
            var messages: std.array_list.Managed(json.Value) = .init(a);
            try json.put(a, result, "pending_messages", .{ .array = messages });
            try json.put(
                a,
                result,
                "pending_message_count",
                try counter(a, task.messages.items.len),
            );
            try json.put(a, result, "pending_messages_truncated", .{ .bool = false });
            try json.put(a, result, "message_history", json.string("task.events"));
            for (task.messages.items[0..@min(
                task.messages.items.len,
                (protocol.Limits{}).pending_message_page,
            )]) |message_id| {
                const bytes = (try self.service.namespace.store.recordBytes(
                    a,
                    "message",
                    message_id,
                    id,
                )) orelse return error.CorruptState;
                defer a.free(bytes);
                var saved = try contracts.decodeOwned(state.Message, a, bytes);
                defer saved.deinit();
                try messages.append(try state.messageData(a, saved.value, saved.value.disposition));
                try json.put(a, result, "pending_messages", .{ .array = messages });
                if (!try json.fits(a, result.*, json.projection_limits)) {
                    messages.items.len -= 1;
                    break;
                }
            }
            try json.put(a, result, "pending_messages", .{ .array = messages });
            try json.put(a, result, "pending_messages_truncated", .{
                .bool = messages.items.len != task.messages.items.len,
            });
        }
        fn snapshotQuestion(
            self: *Self,
            a: std.mem.Allocator,
            id: state.TaskId,
            residual: ?state.Digest,
            result: *json.Value,
        ) !void {
            if (try self.service.pendingControllerQuestion(a, id, residual)) |pending| {
                var question = pending;
                defer question.deinit();
                const bytes = try self.service.namespace.store.object(
                    a,
                    question.value.prompt,
                    null,
                );
                defer a.free(bytes);
                try json.put(
                    a,
                    result,
                    "question",
                    try self.projectQuestion(
                        a,
                        id,
                        try state.questionData(a, question.value, bytes),
                    ),
                );
            } else try json.put(a, result, "question", .null);
        }
        fn snapshotRecovery(
            self: *Self,
            a: std.mem.Allocator,
            id: state.TaskId,
            residual: ?state.Digest,
            work: ?state.Digest,
            result: *json.Value,
        ) !void {
            var recovery: json.Value = .null;
            if (residual) |selected| try json.put(
                a,
                result,
                "residual_id",
                try hexadecimal(a, selected),
            );
            if (work) |selected| try json.put(a, result, "work_id", try hexadecimal(a, selected));
            const action = try self.service.subjectAction(a, .{
                .task = id,
                .residual = residual,
                .work = work,
            });
            switch (action) {
                .none => {},
                .recovery => |available| {
                    recovery = json.object();
                    try json.put(
                        a,
                        &recovery,
                        "occurrence_id",
                        try hexadecimal(a, available.occurrence),
                    );
                    try json.put(a, &recovery, "attempt_id", try hexadecimal(a, available.attempt));
                    var mechanisms: std.array_list.Managed(json.Value) = .init(a);
                    for (available.mechanisms) |mechanism| try mechanisms.append(
                        json.string(@tagName(mechanism)),
                    );
                    try json.put(a, &recovery, "mechanisms", .{ .array = mechanisms });
                },
                inline .unknown_child, .disposition => |selection, tag| {
                    const child = tag == .unknown_child;
                    const field_name = if (child) "work_id" else "residual_id";
                    var fields = try selectionFields(a, selection);
                    try json.put(a, &fields, field_name, result.object.get(field_name).?);
                    try json.put(a, result, @tagName(tag), fields);
                },
            }
            try json.put(a, result, "recovery", recovery);
        }
        fn selectionFields(
            a: std.mem.Allocator,
            selection: tasks.SubjectAction.Selection,
        ) !json.Value {
            var fields = json.object();
            try json.put(a, &fields, "occurrence_id", try hexadecimal(a, selection.occurrence));
            try json.put(a, &fields, "attempt_id", try hexadecimal(a, selection.attempt));
            const control = try counter(a, selection.control_revision);
            try json.put(a, &fields, "control_revision", control);
            const execution = try counter(a, selection.execution_revision);
            try json.put(a, &fields, "execution_revision", execution);
            return fields;
        }

        fn projectQuestion(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            value: json.Value,
        ) !json.Value {
            if (json.get(value, "prompt_ref") != null) return value;
            const prompt = json.get(value, "prompt") orelse return error.CorruptState;
            if (try json.fits(a, prompt, json.payload_limits)) return value;
            const id = try identifier(32, try field(value, "question_id"));
            const bytes = (try self.service.namespace.store.recordBytes(
                a,
                "question",
                id,
                task_id,
            )) orelse return error.CorruptState;
            defer a.free(bytes);
            var question = try contracts.decodeOwned(state.Question, a, bytes);
            defer question.deinit();
            var ref = try reference(
                a,
                question.value.prompt.digest,
                question.value.prompt,
                "agent-native-question-prompt.v1",
            );
            try json.put(a, &ref, "question_id", try hexadecimal(a, id));
            var result = value;
            _ = result.object.swapRemove("prompt");
            try json.put(a, &result, "prompt_ref", ref);
            return result;
        }

        pub fn admission(self: *Self, a: std.mem.Allocator, admitted: tasks.Admission) !json.Value {
            try self.service.namespace.barrier();
            var result = try self.snapshot(a, admitted.receipt.task);
            try json.put(a, &result, "receipt_id", try hexadecimal(a, admitted.receipt.id));
            try json.put(a, &result, "receipt_revision", try counter(a, admitted.receipt.revision));
            try json.put(a, &result, "replayed", .{ .bool = admitted.replayed });
            try json.put(
                a,
                &result,
                "disposition",
                json.string(@tagName(admitted.receipt.disposition)),
            );
            if (admitted.receipt.message) |id| try json.put(
                a,
                &result,
                "message_id",
                try hexadecimal(a, id),
            );
            if (admitted.receipt.question) |id| try json.put(
                a,
                &result,
                "question_id",
                try hexadecimal(a, id),
            );
            if (admitted.receipt.reconciliation) |id| {
                var decoded = try self.service.reconciliation(a, admitted.receipt.task, id);
                defer decoded.deinit();
                const saved = decoded.value;
                var recovery = json.object();
                try json.put(a, &recovery, "reconciliation_id", try hexadecimal(a, id));
                try json.put(a, &recovery, "occurrence_id", try hexadecimal(a, saved.occurrence));
                try json.put(a, &recovery, "attempt_id", try hexadecimal(a, saved.attempt));
                try json.put(a, &recovery, "status", json.string(@tagName(saved.outcome)));
                try json.put(a, &recovery, "provenance", json.string(@tagName(saved.provenance)));
                try json.put(
                    a,
                    &recovery,
                    "mechanism",
                    json.string(try a.dupe(u8, saved.mechanism.bytes)),
                );
                try json.put(
                    a,
                    &recovery,
                    "mechanism_version",
                    try counter(a, saved.mechanism_version),
                );
                try json.put(
                    a,
                    &recovery,
                    "reason",
                    if (saved.outcome == .unresolved) json.string(
                        @tagName(saved.outcome.unresolved),
                    ) else .null,
                );
                try json.put(a, &result, "reconciliation", recovery);
            }
            return result;
        }

        fn sealedEventTask(
            self: *Self,
            a: std.mem.Allocator,
            id: state.TaskId,
        ) !contracts.Decoded(state.Task) {
            try self.service.namespace.barrier();
            return self.service.task(a, id);
        }

        pub fn events(
            self: *Self,
            a: std.mem.Allocator,
            id: state.TaskId,
            after: u64,
            limit: u32,
        ) !json.Value {
            var decoded = try self.sealedEventTask(a, id);
            defer decoded.deinit();
            const task = decoded.value;
            if (after < task.event_floor - 1) return error.CursorExpired;
            if (after > task.event_high) return error.InvalidParams;
            const records = try self.service.namespace.store.eventsAfter(a, id, after, limit);
            defer {
                for (records) |bytes| a.free(bytes);
                a.free(records);
            }
            if (records.len == 0 and after < task.event_high) return error.CorruptState;
            var items: std.array_list.Managed(json.Value) = .init(a);
            var next = after;
            // A page is one bounded result even inside a 16-call batch. Event
            // data is at most 48 KiB; reserve room for the page/RPC envelopes.
            var encoded_bytes: usize = 1024;
            for (records) |bytes| {
                var saved = try contracts.decodeOwned(state.Event, a, bytes);
                defer saved.deinit();
                const event = saved.value;
                if (event.seq != next + 1 or !std.mem.eql(
                    u8,
                    &event.task,
                    &id,
                )) return error.CorruptState;
                const item = try self.projectEvent(a, id, event);
                const encoded = try json.canonical(a, item);
                defer a.free(encoded);
                if (encoded.len + 1 > (protocol.Limits{}).inline_bytes - encoded_bytes) {
                    if (items.items.len == 0) return error.CorruptState;
                    break;
                }
                encoded_bytes += encoded.len + 1;
                try items.append(item);
                // The page adds one object and a fixed small cursor envelope;
                // reserve those tokens before accepting the next complete event.
                if (!try json.fits(a, .{ .array = items }, .{
                    .bytes = json.projection_limits.bytes - 1024,
                    .depth = json.projection_limits.depth - 1,
                    .tokens = json.projection_limits.tokens - 32,
                })) {
                    _ = items.pop();
                    if (items.items.len == 0) return error.CorruptState;
                    break;
                }
                next = event.seq;
            }
            var result = json.object();
            try json.put(a, &result, "events", .{ .array = items });
            try json.put(a, &result, "earliest_available_seq", try counter(a, task.event_floor));
            try json.put(a, &result, "high_water_seq", try counter(a, task.event_high));
            try json.put(a, &result, "next_after_seq", try counter(a, next));
            try json.put(a, &result, "has_more", .{ .bool = next < task.event_high });
            return result;
        }

        fn projectEvent(
            self: *Self,
            a: std.mem.Allocator,
            id: state.TaskId,
            event: state.Event,
        ) !json.Value {
            var item = json.object();
            try json.put(a, &item, "task_id", try hexadecimal(a, id));
            try json.put(a, &item, "seq", try counter(a, event.seq));
            try json.put(a, &item, "revision", try counter(a, event.revision));
            try json.put(a, &item, "type", json.string(@tagName(event.kind)));
            const data_value = (try json.parse(a, event.data.bytes, .{
                .bytes = 48 * 1024,
                .depth = 33,
            })).value;
            try json.put(
                a,
                &item,
                "data",
                if (event.kind == .input_required) try self.projectQuestion(
                    a,
                    id,
                    data_value,
                ) else data_value,
            );
            return item;
        }

        fn taskResult(self: *Self, a: std.mem.Allocator, id: state.TaskId) !json.Value {
            var output = try self.snapshot(a, id);
            var decoded = try self.service.task(a, id);
            defer decoded.deinit();
            const task = decoded.value;
            try json.put(a, &output, "ready", .{ .bool = task.terminal() });
            if (!task.terminal()) return output;
            const result = task.result orelse return error.CorruptState;
            var outcome = json.object();
            try json.put(a, &outcome, "type", json.string(@tagName(task.outcome_kind)));
            if (task.outcome_kind == .completed) {
                // Keep integrity/missing-object checks without materializing a
                // large wire result just to return its existing public reference.
                try self.service.namespace.store.objectRange(result, 0, &.{});
                try json.put(
                    a,
                    &outcome,
                    "schema_id",
                    json.string(try a.dupe(u8, task.output_schema_id.bytes)),
                );
                try self.resultValue(a, &outcome, task);
            } else {
                const bytes = try self.service.namespace.store.object(a, result, null);
                defer a.free(bytes);
                var saved = try data.invocation.decode(data.invocation.Outcome, a, bytes);
                defer saved.deinit();
                switch (saved.value) {
                    .failed => {
                        try json.put(
                            a,
                            &outcome,
                            "schema_id",
                            json.string(try a.dupe(u8, task.failure_schema_id.bytes)),
                        );
                        try self.resultValue(a, &outcome, task);
                        try json.put(a, &outcome, "cleanup_complete", .{
                            .bool = tasks.cleanupComplete(saved.value),
                        });
                    },
                    .cancelled => {
                        try json.put(a, &outcome, "cleanup_complete", .{
                            .bool = tasks.cleanupComplete(saved.value),
                        });
                    },
                    else => return error.CorruptState,
                }
            }
            try json.put(a, &output, "outcome", outcome);
            return output;
        }
        fn resultValue(
            self: *Self,
            a: std.mem.Allocator,
            output: *json.Value,
            task: state.Task,
        ) !void {
            const ref = task.client_result orelse return error.CorruptState;
            if (task.result_artifact == null and ref.bytes <= json.payload_limits.bytes) {
                const bytes = try self.service.namespace.store.object(a, ref, 60 * 1024);
                defer a.free(bytes);
                const value = (try json.parseAsset(a, bytes, 60 * 1024)).value;
                if (try json.fits(a, value, json.payload_limits)) {
                    try json.put(a, output, "value", value);
                    return;
                }
            }
            try json.put(
                a,
                output,
                "value_ref",
                try reference(
                    a,
                    task.result_artifact orelse ref.digest,
                    ref,
                    if (task.outcome_kind == .completed)
                        task.output_schema_id.bytes
                    else
                        task.failure_schema_id.bytes,
                ),
            );
        }

        pub fn refusal(self: *Self) state.CutRecord {
            return self.service.scheduling.cut_refusal;
        }
        pub fn refusalHint(self: *Self) []const u8 {
            if (self.service.scheduling.cut_cancel_refused) return "change_premises";
            return "cancel_or_change_premises";
        }
        fn cutRefusal(self: *Self, a: std.mem.Allocator, task: state.Task) !?json.Value {
            const store = &self.service.namespace.store;
            if (task.controller_succession) |boot| {
                const kind = "controller_succession";
                const bytes = try store.recordBytes(a, kind, boot, task.id) orelse return null;
                defer a.free(bytes);
                var saved = try contracts.decodeOwned(state.ControllerSuccession, a, bytes);
                defer saved.deinit();
                const record = saved.value.cut orelse return null;
                if (record.class != null) return try refusalJson(a, record);
            }
            const id = task.id;
            const identity = state.controllerExecutionIdentity(id);
            const bytes = try store.recordBytes(a, "root_operation", identity, id) orelse
                return null;
            defer a.free(bytes);
            var saved = try contracts.decodeOwned(state.RootOperation, a, bytes);
            defer saved.deinit();
            const record = saved.value.cut orelse return null;
            if (record.class == null) return null;
            return try refusalJson(a, record);
        }
        pub fn cursorRange(
            self: *Self,
            a: std.mem.Allocator,
            params: json.Value,
        ) !struct {
            first: u64,
            last: u64,
        } {
            const id = try identifier(16, try field(params, "task_id"));
            var task = try self.sealedEventTask(a, id);
            defer task.deinit();
            return .{ .first = task.value.event_floor, .last = task.value.event_high };
        }

        fn artifactRead(self: *Self, a: std.mem.Allocator, params: json.Value) !json.Value {
            const request = try discovery.artifactRequest(params);
            const id = request.id;
            const offset = request.offset;
            const length = request.length;
            const task_value = json.get(params, "task_id") orelse {
                if (json.get(params, "question_id") != null) return error.InvalidParams;
                return discovery.artifactChunk(
                    a,
                    try self.service.schemaArtifact(id),
                    offset,
                    length,
                );
            };
            const task_id = try identifier(16, task_value);
            var task = try self.service.task(a, task_id);
            defer task.deinit();
            if (json.get(params, "question_id")) |question_value| {
                return self.questionArtifact(a, task_id, question_value, request);
            }
            if (task.value.client_result == null or !std.mem.eql(
                u8,
                &(task.value.result_artifact orelse task.value.client_result.?.digest),
                &id,
            ))
                return self.objectChunk(
                    a,
                    try self.service.projectedArtifact(a, task_id, id),
                    offset,
                    length,
                );
            const public_result = task.value.client_result.?;
            const published = task.value.result_artifact orelse public_result.digest;
            if (!std.mem.eql(u8, &published, &id)) return error.ArtifactUnavailable;
            if (task.value.result_artifact == null) return self.objectChunk(
                a,
                public_result,
                offset,
                length,
            );
            const encoded = (try self.service.namespace.store.recordBytes(
                a,
                "artifact",
                id,
                task_id,
            )) orelse return error.ArtifactUnavailable;
            defer a.free(encoded);
            var saved = try contracts.decodeOwned(state.Artifact, a, encoded);
            defer saved.deinit();
            const artifact = saved.value;
            if (artifact.task == null or !std.mem.eql(
                u8,
                &artifact.task.?,
                &task_id,
            ) or !std.mem.eql(u8, &artifact.id, &id)) return error.CorruptState;
            return self.objectChunk(a, artifact.value, offset, length);
        }

        fn questionArtifact(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            question_value: json.Value,
            request: discovery.ArtifactRequest,
        ) !json.Value {
            const id = request.id;
            const offset = request.offset;
            const length = request.length;

            const question_id = try identifier(32, question_value);
            const bytes = (try self.service.namespace.store.recordBytes(
                a,
                "question",
                question_id,
                task_id,
            )) orelse return error.ArtifactUnavailable;
            defer a.free(bytes);
            var question = try contracts.decodeOwned(state.Question, a, bytes);
            defer question.deinit();
            if (!std.mem.eql(u8, &question.value.task, &task_id) or !std.mem.eql(
                u8,
                &question.value.id,
                &question_id,
            )) return error.CorruptState;
            if (!std.mem.eql(
                u8,
                &question.value.prompt.digest,
                &id,
            )) return error.ArtifactUnavailable;
            return self.objectChunk(a, question.value.prompt, offset, length);
        }

        fn objectChunk(
            self: *Self,
            a: std.mem.Allocator,
            ref: state.Reference,
            offset: u64,
            length: u32,
        ) !json.Value {
            if (offset > ref.bytes) return error.InvalidParams;
            const bytes = try a.alloc(u8, @intCast(@min(length, ref.bytes - offset)));
            defer a.free(bytes);
            try self.service.namespace.store.objectRange(ref, @intCast(offset), bytes);
            return discovery.artifactRange(a, ref.digest, ref.bytes, offset, bytes);
        }

        fn nextEvent(self: *Self, a: std.mem.Allocator, subscription: Subscription) !json.Value {
            if (subscription.history_generation != self.service.namespace.event_history_generation)
                return error.CursorExpired;
            return self.events(a, subscription.task, subscription.after, 1);
        }

        /// Called only after the subscribe response has entered the ordered
        /// writer. There is one cursor for both historical and newly saved data.
        pub fn notification(self: *Self, a: std.mem.Allocator) !?json.Value {
            for (&self.subscriptions) |*slot| if (slot.*) |subscription| {
                const page = self.nextEvent(a, subscription) catch |err| {
                    if (err != error.CursorExpired) return err;
                    var task = try self.sealedEventTask(a, subscription.task);
                    defer task.deinit();
                    var params = json.object();
                    try json.put(
                        a,
                        &params,
                        "subscription_id",
                        try hexadecimal(a, subscription.id),
                    );
                    try json.put(a, &params, "task_id", try hexadecimal(a, subscription.task));
                    try json.put(a, &params, "reason", json.string("CursorExpired"));
                    try json.put(
                        a,
                        &params,
                        "earliest_available_seq",
                        try counter(a, task.value.event_floor),
                    );
                    try json.put(
                        a,
                        &params,
                        "high_water_seq",
                        try counter(a, task.value.event_high),
                    );
                    const notice = try protocol.notification(a, "subscription.closed", params);
                    slot.* = null;
                    return notice;
                };
                const events_value = page.object.get("events").?.array.items;
                if (events_value.len == 0) continue;
                var params = json.object();
                try json.put(a, &params, "subscription_id", try hexadecimal(a, subscription.id));
                try json.put(a, &params, "event", events_value[0]);
                const notice = try protocol.notification(a, "task.event", params);
                slot.*.?.after = try json.decimal(u64, page.object.get("next_after_seq").?);
                return notice;
            };
            return null;
        }

        pub fn call(
            self: *Self,
            a: std.mem.Allocator,
            method: protocol.Method,
            params: json.Value,
        ) !json.Value {
            if (!acknowledgesAdmission(method)) try self.service.namespace.barrier();
            // A batch retains responses, not full object/decoder scratch from
            // earlier members. The service owns the reclaimable host budget;
            // backing this arena with the response arena would retain it again.
            var scratch = std.heap.ArenaAllocator.init(self.service.allocator);
            defer scratch.deinit();
            const prior = switch (method) {
                .@"task.subscribe", .@"task.unsubscribe" => self.*,
                else => null,
            };
            errdefer if (prior) |saved| {
                self.* = saved;
            };
            const result = self.dispatch(scratch.allocator(), method, params) catch |err| {
                if (!self.service.namespace.store.fenced) try self.service.namespace.barrier();
                return err;
            };
            return json.copy(a, result);
        }

        fn dispatchPlacement(self: *Self, a: std.mem.Allocator, params: json.Value) !json.Value {
            return self.service.placementRequest(
                a,
                try values.fromJson(
                    @import("placement.zig").Request,
                    a,
                    try field(params, "request"),
                ),
            );
        }

        fn dispatchTaskSubmit(self: *Self, a: std.mem.Allocator, params: json.Value) !json.Value {
            if (!std.mem.eql(
                u8,
                try json.text(try field(params, "application_id")),
                Types.application_id,
            ) or !std.mem.eql(
                u8,
                try json.text(try field(params, "profile_id")),
                self.service.profile.id,
            )) return error.NotFound;
            return self.admission(
                a,
                try self.service.submit(
                    a,
                    try operationId(params),
                    try typed(
                        Types.Input,
                        a,
                        try field(params, "input"),
                        Types.input_schema_id,
                    ),
                ),
            );
        }

        fn dispatchTaskMessage(self: *Self, a: std.mem.Allocator, params: json.Value) !json.Value {
            return self.admission(
                a,
                try self.service.message(
                    a,
                    try operationId(params),
                    try identifier(16, try field(params, "task_id")),
                    try typed(
                        Types.Message,
                        a,
                        try field(params, "message"),
                        Types.message_schema_id,
                    ),
                ),
            );
        }

        fn dispatchTaskRespond(self: *Self, a: std.mem.Allocator, params: json.Value) !json.Value {
            const answer = try field(params, "answer");
            try protocol.closed(answer, .{ .required = &.{ "schema_id", "value" } });
            try inlineValue(a, try field(answer, "value"));
            return self.admission(
                a,
                try self.service.respond(
                    a,
                    try operationId(params),
                    try identifier(16, try field(params, "task_id")),
                    try identifier(32, try field(params, "question_id")),
                    try json.decimal(u64, try field(params, "question_revision")),
                    try identifier(32, try field(params, "request_digest")),
                    try json.text(try field(answer, "schema_id")),
                    try field(answer, "value"),
                ),
            );
        }

        fn dispatchTaskCancel(self: *Self, a: std.mem.Allocator, params: json.Value) !json.Value {
            const operation = try operationId(params);
            const task = try identifier(16, try field(params, "task_id"));
            const reason = if (json.get(params, "reason")) |value|
                try json.text(value)
            else
                "client requested cancellation";
            if (json.get(params, "unknown_child")) |selected| {
                try protocol.closed(selected, .{ .required = &.{
                    "work_id",            "occurrence_id",    "attempt_id",
                    "execution_revision", "control_revision",
                } });
                return self.admission(a, try self.service.workspaceControl(
                    a,
                    operation,
                    task,
                    try identifier(32, try field(selected, "work_id")),
                    try json.decimal(u64, try field(selected, "execution_revision")),
                    try json.decimal(u64, try field(selected, "control_revision")),
                    .{ .cancel_unknown = .{
                        .occurrence = try identifier(32, try field(selected, "occurrence_id")),
                        .attempt = try identifier(32, try field(selected, "attempt_id")),
                        .reason = .{ .bytes = reason },
                    } },
                ));
            }
            return self.admission(a, try self.service.requestCancel(a, operation, task, reason));
        }

        fn dispatchTaskDisposition(
            self: *Self,
            a: std.mem.Allocator,
            params: json.Value,
        ) !json.Value {
            const encoded = try field(params, "reply");
            try inlineValue(a, encoded);
            return self.admission(a, try self.service.disposeCapture(
                a,
                try operationId(params),
                try identifier(16, try field(params, "task_id")),
                try identifier(32, try field(params, "residual_id")),
                try json.decimal(u64, try field(params, "execution_revision")),
                try json.decimal(u64, try field(params, "control_revision")),
                .{
                    .occurrence = try identifier(32, try field(params, "occurrence_id")),
                    .attempt = try identifier(32, try field(params, "attempt_id")),
                    .value = try values.fromJson(contracts.Bytes(null), a, encoded),
                },
            ));
        }
        fn dispatchTaskResume(self: *Self, a: std.mem.Allocator, params: json.Value) !json.Value {
            return self.admission(
                a,
                try self.service.resumeTask(
                    a,
                    try operationId(params),
                    try identifier(16, try field(params, "task_id")),
                    try json.decimal(u64, try field(params, "expected_revision")),
                ),
            );
        }

        fn dispatchTaskAdopt(self: *Self, a: std.mem.Allocator, params: json.Value) !json.Value {
            return self.admission(
                a,
                try self.service.adoptController(
                    a,
                    try operationId(params),
                    try identifier(16, try field(params, "task_id")),
                    try json.decimal(u64, try field(params, "expected_revision")),
                    try values.fromJson(
                        contracts.workspace.Adoption,
                        a,
                        try field(params, "adoption"),
                    ),
                ),
            );
        }

        fn dispatchTaskReconcile(
            self: *Self,
            a: std.mem.Allocator,
            params: json.Value,
        ) !json.Value {
            try protocol.closed(params, protocol.fields(.@"task.reconcile"));
            const recovery = try field(params, "recovery");
            try protocol.closed(recovery, .{ .required = &.{"mechanism"} });
            const mechanism = std.meta.stringToEnum(
                state.RecoveryRequest,
                try json.text(try field(recovery, "mechanism")),
            ) orelse return error.InvalidParams;
            return self.admission(
                a,
                try self.service.reconcile(
                    a,
                    try operationId(params),
                    try identifier(16, try field(params, "task_id")),
                    try json.decimal(u64, try field(params, "expected_revision")),
                    try identifier(32, try field(params, "occurrence_id")),
                    try identifier(32, try field(params, "attempt_id")),
                    mechanism,
                ),
            );
        }

        fn dispatchTaskStatus(self: *Self, a: std.mem.Allocator, params: json.Value) !json.Value {
            if (json.get(params, "work_id") != null and json.get(params, "residual_id") != null)
                return error.InvalidParams;
            return self.subjectSnapshot(
                a,
                try identifier(16, try field(params, "task_id")),
                if (json.get(params, "residual_id")) |id| try identifier(32, id) else null,
                if (json.get(params, "work_id")) |id| try identifier(32, id) else null,
            );
        }

        fn dispatchTaskResult(self: *Self, a: std.mem.Allocator, params: json.Value) !json.Value {
            return self.taskResult(
                a,
                try identifier(16, try field(params, "task_id")),
            );
        }

        fn dispatchTaskEvents(self: *Self, a: std.mem.Allocator, params: json.Value) !json.Value {
            const limit = if (json.get(
                params,
                "limit",
            )) |limit| try json.numberInteger(
                u32,
                if (limit == .number_string) limit.number_string else return error.InvalidParams,
            ) else @as(u32, 16);
            if (limit == 0 or limit > 128) return error.InvalidParams;
            return self.events(
                a,
                try identifier(16, try field(params, "task_id")),
                try json.decimal(u64, try field(params, "after_seq")),
                if (self.batch) 1 else limit,
            );
        }

        fn dispatchArtifactRead(self: *Self, a: std.mem.Allocator, params: json.Value) !json.Value {
            return self.artifactRead(a, params);
        }

        fn dispatchTaskSubscribe(
            self: *Self,
            a: std.mem.Allocator,
            params: json.Value,
        ) !json.Value {
            const task_id = try identifier(16, try field(params, "task_id"));
            const after = try json.decimal(u64, try field(params, "after_seq"));
            var result_value = try self.events(a, task_id, after, 1);
            _ = result_value.object.swapRemove("events");
            _ = result_value.object.swapRemove("next_after_seq");
            _ = result_value.object.swapRemove("has_more");
            try json.put(a, &result_value, "after_seq", try counter(a, after));
            for (&self.subscriptions) |*slot| if (slot.* == null) {
                var id: [16]u8 = undefined;
                if (self.subscription_counter == 0) try self.service.io.randomSecure(
                    &self.subscription_nonce,
                );
                self.subscription_counter = try std.math.add(
                    u64,
                    self.subscription_counter,
                    1,
                );
                @memcpy(id[0..8], &self.subscription_nonce);
                std.mem.writeInt(u64, id[8..16], self.subscription_counter, .big);
                slot.* = .{
                    .id = id,
                    .task = task_id,
                    .after = after,
                    .history_generation = self.service.namespace.event_history_generation,
                };
                try json.put(a, &result_value, "subscription_id", try hexadecimal(a, id));
                return result_value;
            };
            return error.Capacity;
        }

        fn dispatchTaskUnsubscribe(
            self: *Self,
            _: std.mem.Allocator,
            params: json.Value,
        ) !json.Value {
            const id = try identifier(16, try field(params, "subscription_id"));
            for (&self.subscriptions) |*slot| if (slot.*) |subscription| {
                if (std.mem.eql(u8, &subscription.id, &id)) {
                    slot.* = null;
                    return json.object();
                }
            };
            return error.NotFound;
        }

        fn dispatch(
            self: *Self,
            a: std.mem.Allocator,
            method: protocol.Method,
            params: json.Value,
        ) !json.Value {
            switch (method) {
                .placement => return self.dispatchPlacement(a, params),
                .@"task.submit" => return self.dispatchTaskSubmit(a, params),
                .@"task.message" => return self.dispatchTaskMessage(a, params),
                .@"task.respond" => return self.dispatchTaskRespond(a, params),
                .@"task.cancel" => return self.dispatchTaskCancel(a, params),
                .@"task.dispose" => return self.dispatchTaskDisposition(a, params),
                .@"task.resume" => return self.dispatchTaskResume(a, params),
                .@"task.adopt" => return self.dispatchTaskAdopt(a, params),
                .@"task.reconcile" => return self.dispatchTaskReconcile(a, params),
                .@"task.status" => return self.dispatchTaskStatus(a, params),
                .@"task.result" => return self.dispatchTaskResult(a, params),
                .@"task.events" => return self.dispatchTaskEvents(a, params),
                .@"artifact.read" => return self.dispatchArtifactRead(a, params),
                .@"task.subscribe" => return self.dispatchTaskSubscribe(a, params),
                .@"task.unsubscribe" => return self.dispatchTaskUnsubscribe(a, params),

                else => return error.UnsupportedCapability,
            }
        }
    };
}

test "client inline values obey the advertised byte cap before typed admission" {
    const a = std.testing.allocator;
    const limit = (protocol.Limits{}).inline_bytes;
    const buffer = try a.alloc(u8, limit - 1);
    defer a.free(buffer);
    @memset(buffer, 'a');
    try inlineValue(a, json.string(buffer[0 .. limit - 2]));
    try std.testing.expectError(error.Capacity, inlineValue(a, json.string(buffer)));
}
