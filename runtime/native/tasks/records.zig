const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const storage = @import("../store.zig");
const json = @import("../json.zig");
const workspace = @import("../workspace_state.zig");
const task_types = @import("types.zig");
const Admission = task_types.Admission;
const Ownership = task_types.Ownership;
const name = task_types.name;
const operation = task_types.operation;

pub const Transition = union(enum) {
    durable: []const u8,
    root_cut,
    root_terminal,
    capture,
    interpretation,

    fn finish(self: Transition, namespace: *@import("../namespace.zig").Namespace) !void {
        const label = switch (self) {
            .durable => |label| return namespace.commit(label),
            .root_terminal => return namespace.commit("world.advance"),
            .root_cut => "world.advance",
            .capture => "effect.capture",
            .interpretation => "effect.interpret",
        };
        try namespace.commit(label);
    }
};

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const allowed = Lifecycle.allowed;
        const claim = Scheduling.claim;
        const ensureOwnershipCapacity = Scheduling.ensureOwnershipCapacity;
        const store = Lifecycle.store;
        const workspaceWaitWakeups = Waits.workspaceWaitWakeups;
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Scheduling = @import("scheduling.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Waits = @import("workspace_waits.zig").Operations(Types, Self);
        pub fn read(
            self: *Self,
            a: std.mem.Allocator,
            comptime kind: storage.RecordKind,
            id: state.Digest,
            task_id: state.TaskId,
        ) !contracts.Decoded(storage.Record(@tagName(kind))) {
            const key = @tagName(kind);
            return record(self, storage.Record(key), a, key, id, task_id);
        }
        pub fn record(
            self: *Self,
            comptime T: type,
            a: std.mem.Allocator,
            comptime kind: []const u8,
            id: state.Digest,
            task_id: state.TaskId,
        ) !contracts.Decoded(T) {
            if (T != storage.Record(kind)) @compileError("native record type/kind mismatch");
            const bytes = (try store(self).recordBytes(a, kind, id, task_id)) orelse
                return error.CorruptState;
            defer a.free(bytes);
            const placement = @import("../placement.zig");
            if (T == placement.Snapshot) return placement.decodeSnapshot(a, bytes);
            return contracts.decodeOwned(T, a, bytes);
        }
        pub fn findResidual(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            id: state.Digest,
        ) !?contracts.Decoded(state.ControllerResidual) {
            const bytes = try store(self).recordBytes(a, "controller_residual", id, task) orelse
                return null;
            defer a.free(bytes);
            var saved = try contracts.decodeOwned(state.ControllerResidual, a, bytes);
            errdefer saved.deinit();
            if (!contracts.eql(saved.value.id, id) or !contracts.eql(saved.value.task, task))
                return error.CorruptState;
            return saved;
        }
        pub fn replay(
            self: *Self,
            a: std.mem.Allocator,
            id: []const u8,
            request: state.Digest,
        ) !?Admission {
            try allowed(self);
            const key = try issuedKey(self, a, id);
            const live = self.workspace_replay == null;
            const bytes = try store(self).findReceipt(a, key.bytes(), request, live) orelse {
                if (self.workspace_replay != null) return error.InvalidArchive;
                return null;
            };
            defer a.free(bytes);
            var decoded = try decodeReceipt(self, a, id, key, bytes);
            defer decoded.deinit();
            var bound_task = try self.task(a, decoded.value.task);
            defer bound_task.deinit();
            var saved = decoded.value;
            saved.client_operation_id = .{
                .bytes = try a.dupe(u8, saved.client_operation_id.bytes),
            };
            if (self.workspace_replay != null and saved.method != .workspace)
                return error.InvalidArchive;
            return .{
                .receipt = saved,
                .replayed = if (self.workspace_replay) |replay_only| replay_only.replayed else true,
            };
        }
        pub fn issue(self: *Self, id: []const u8) ?[]const u8 {
            const prior = self.owner_operation;
            self.owner_operation = id;
            return prior;
        }
        pub fn ownerIssued(self: *Self, id: []const u8) bool {
            const issued = self.owner_operation orelse return false;
            return std.mem.eql(u8, id, issued);
        }
        pub const IssuedKey = struct {
            tagged: [65]u8,
            owner: bool,

            pub fn bytes(key: *const IssuedKey) []const u8 {
                return if (key.owner) &key.tagged else key.tagged[1..];
            }
            pub fn identity(key: *const IssuedKey, request: state.Digest) state.Digest {
                return storage.digest("protean.owner-receipt/1" ++ key.tagged ++ request);
            }
        };
        pub fn issuedKey(self: *Self, a: std.mem.Allocator, id: []const u8) !IssuedKey {
            return .{
                .tagged = [1]u8{'!'} ++ try operationKey(self, a, id),
                .owner = ownerIssued(self, id),
            };
        }
        pub fn decodeReceipt(
            self: *Self,
            a: std.mem.Allocator,
            id: []const u8,
            key: IssuedKey,
            bytes: []const u8,
        ) !contracts.Decoded(state.Receipt) {
            var decoded = try contracts.decodeOwned(state.Receipt, a, bytes);
            errdefer decoded.deinit();
            decoded.value.disposition = decoded.value.publicDisposition();
            const value = decoded.value;
            if (std.mem.eql(u8, value.client_operation_id.bytes, id)) return decoded;
            if (key.owner or value.method != .respond) return error.CorruptState;
            if (!try matchesReceipt(self, a, key.bytes(), bytes, value)) return error.CorruptState;
            return decoded;
        }
        const placement_prefix = "placement-import:";

        pub fn placementName(archive: state.Digest) [placement_prefix.len + 64]u8 {
            return placement_prefix.* ++ std.fmt.bytesToHex(archive, .lower);
        }
        fn matchesPlacement(self: *Self, a: std.mem.Allocator, value: state.Receipt) !bool {
            const id = value.client_operation_id.bytes;
            if (id.len != placement_prefix.len + 64 or
                !std.mem.startsWith(u8, id, placement_prefix)) return false;
            var archive: state.Digest = undefined;
            const suffix = id[placement_prefix.len..];
            _ = std.fmt.hexToBytes(&archive, suffix) catch return false;
            if (!std.mem.eql(u8, id, &placementName(archive))) return false;
            const bytes = try store(self).recordBytes(a, "origin", archive, value.task) orelse
                return false;
            defer a.free(bytes);
            var saved = try contracts.decodeOwned(state.Origin, a, bytes);
            defer saved.deinit();
            const origin = saved.value;
            const transfer = origin.transfer orelse return false;
            return contracts.eql(origin.task, value.task) and contracts.eql(origin.id, archive) and
                value.revision > 0 and origin.source_revision == value.revision - 1 and
                contracts.eql(value.request_digest, try task_types.placementImportDigest(
                    a,
                    archive,
                    transfer,
                ));
        }
        pub fn matchesReceipt(
            self: *Self,
            a: std.mem.Allocator,
            stored: []const u8,
            bytes: []const u8,
            value: state.Receipt,
        ) !bool {
            var key = issuedKey(self, a, value.client_operation_id.bytes) catch |err| switch (err) {
                error.InvalidParams => return false,
                else => return err,
            };
            key.owner = stored.len == key.tagged.len;
            if (key.owner) {
                if (!contracts.eql(key.identity(value.request_digest), value.id)) return false;
                switch (value.method) {
                    .workspace, .cancel => {},
                    .import_checkpoint => if (!try matchesPlacement(self, a, value)) return false,
                    else => return false,
                }
            }
            if (!std.mem.eql(u8, stored, key.bytes()) and
                (stored.len != 64 or value.method != .respond or
                    value.disposition != .answer_acquired or value.question == null or
                    value.message != null)) return false;
            const original = try store(self).savedReceipt(a, key.bytes()) orelse return false;
            defer a.free(original);
            return std.mem.eql(u8, bytes, original);
        }
        pub fn operationKey(self: *Self, a: std.mem.Allocator, id: []const u8) ![64]u8 {
            const Key = struct {
                principal: state.Name,
                tenant: state.Name,
                operation_id: state.Name,
            };
            return std.fmt.bytesToHex(
                try operation(Key, a, .{
                    .principal = try name(self.profile.authority.principal),
                    .tenant = try name(self.profile.authority.tenant),
                    .operation_id = try name(id),
                }),
                .lower,
            );
        }
        pub fn receipt(
            self: *Self,
            a: std.mem.Allocator,
            method: state.Method,
            id: []const u8,
            request: state.Digest,
            task_value: state.Task,
            disposition: state.Disposition,
            message_id: ?state.Digest,
            question: ?state.Digest,
        ) !Admission {
            return recoveryReceipt(
                self,
                a,
                method,
                id,
                request,
                task_value,
                disposition,
                message_id,
                question,
                null,
            );
        }
        pub fn recoveryReceipt(
            self: *Self,
            a: std.mem.Allocator,
            method: state.Method,
            id: []const u8,
            request: state.Digest,
            task_value: state.Task,
            disposition: state.Disposition,
            message_id: ?state.Digest,
            question: ?state.Digest,
            reconciliation_id: ?state.Digest,
        ) !Admission {
            const key = try issuedKey(self, a, id);
            var identity: state.Digest = undefined;
            if (key.owner) {
                identity = key.identity(request);
            } else try self.io.randomSecure(&identity);
            var saved: state.Receipt = .{
                .id = identity,
                .client_operation_id = try name(id),
                .method = method,
                .request_digest = request,
                .task = task_value.id,
                .revision = task_value.revision,
                .disposition = disposition,
                .message = message_id,
                .question = question,
                .reconciliation = reconciliation_id,
            };
            const bytes = try contracts.encodeOwned(state.Receipt, a, saved);
            defer a.free(bytes);
            try store(self).putReceipt(key.bytes(), request, bytes);
            saved.disposition = saved.publicDisposition();
            return .{ .receipt = saved, .replayed = false };
        }
        pub fn event(
            self: *Self,
            value: *state.Task,
            kind: state.EventType,
            bytes: []const u8,
        ) !void {
            return publicationEvent(self, value, kind, bytes, &.{}, null);
        }
        pub fn publicationEvent(
            self: *Self,
            value: *state.Task,
            kind: state.EventType,
            bytes: []const u8,
            publications: []const state.WorkPublication,
            command: ?state.Reference,
        ) !void {
            return subjectPublicationEvent(
                self,
                value,
                kind,
                bytes,
                publications,
                &.{},
                command,
                null,
                null,
            );
        }
        pub fn subjectPublicationEvent(
            self: *Self,
            value: *state.Task,
            kind: state.EventType,
            bytes: []const u8,
            publications: []const state.WorkPublication,
            subjects: []const state.SubjectPublication,
            command: ?state.Reference,
            controller_read: ?state.ControllerReadCut,
            root_publication: ?state.RootPublication,
        ) !void {
            value.event_high = try std.math.add(u64, value.event_high, 1);
            try store(self).putEvent(.{
                .task = value.id,
                .seq = value.event_high,
                .revision = value.revision,
                .kind = kind,
                .data = .{ .bytes = bytes },
                .workspace_publications = .{ .items = publications },
                .workspace_command = command,
                .subject_publications = .{ .items = subjects },
                .controller_read = controller_read,
                .root_publication = root_publication,
            });
        }
        pub fn messageEvent(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            kind: state.EventType,
            item: state.Message,
        ) !void {
            const body = try state.messageData(a, item, item.disposition);
            const bytes = try json.canonical(a, body);
            defer a.free(bytes);
            try event(self, value, kind, bytes);
        }
        pub fn persist(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            previous: u64,
            transition: []const u8,
            ownership: Ownership,
        ) !void {
            return persistScheduled(self, a, value, previous, transition, ownership, &.{});
        }
        pub fn persistScheduled(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            previous: u64,
            transition: []const u8,
            ownership: Ownership,
            scheduled: []const workspace.Subject,
        ) !void {
            return persistTransition(
                self,
                a,
                value,
                previous,
                .{ .durable = transition },
                ownership,
                scheduled,
            );
        }
        pub fn persistTransition(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            previous: u64,
            transition: Transition,
            ownership: Ownership,
            scheduled: []const workspace.Subject,
        ) !void {
            var successor = value;
            // Eligibility is derived from the transaction's complete successor.
            // Reserve before commit: an acknowledged event cannot lose its
            // wake-up to allocation failure, or require each producer to notify.
            var wake: std.ArrayList(Waits.Wakeup) = .empty;
            defer wake.deinit(a);
            try workspaceWaitWakeups(self, a, &successor, ownership, &wake);
            if (ownership != .preserve) try ensureOwnershipCapacity(self, value.id);
            try self.runnable.ensureUnusedCapacity(self.allocator, wake.items.len + scheduled.len);
            try store(self).putTask(successor, previous);
            const importing = transition == .durable and
                std.mem.eql(u8, transition.durable, "checkpoint.import");
            if (!importing) {
                const stages = @import("request_stage.zig");
                try stages.reconcileTask(self.namespace, self.certifier, successor);
                if (self.certifier) |owner| {
                    if (transition == .root_terminal) {
                        try stages.retireStopped(owner, successor.id, .terminal);
                        try owner.close(successor.id);
                    } else try owner.pruneSelection(successor.id);
                }
            }
            try transition.finish(self.namespace);
            if (ownership != .preserve) claim(self, value.id);
            if (successor.schedule == .parked and
                (successor.blocker != null or successor.terminal()))
                Scheduling.removeRoot(self, successor.id);
            for (wake.items) |item| Scheduling.wakeWait(self, item);
            for (scheduled) |subject|
                Scheduling.admitPublished(self, subject, successor.current_occurrence);
        }
        pub fn snapshotRecord(
            self: *Self,
            comptime T: type,
            a: std.mem.Allocator,
            comptime kind: []const u8,
            id: state.Digest,
            task_id: state.TaskId,
        ) !state.Reference {
            if (T != storage.Record(kind)) @compileError("native record type/kind mismatch");
            const bytes = (try store(self).recordBytes(a, kind, id, task_id)) orelse
                return error.CorruptState;
            defer a.free(bytes);
            return store(self).putObject(bytes);
        }
    };
}
