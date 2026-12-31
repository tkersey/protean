const std = @import("std");
const contracts = @import("protean_contracts");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const storage = @import("../store.zig");
const registry = @import("../registry.zig");
const workspace = @import("../workspace_state.zig");
const instrument = @import("../workspace_instrument.zig");
const wp = @import("../workspace_projection.zig");
const wc = contracts.workspace;
const task_types = @import("types.zig");
const Work = task_types.Work;
const same = task_types.same;

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const projectionBinding = Worker.projectionBinding;
        const retainedWorkspaceWork = Programs.retainedWorkspaceWork;
        const store = Lifecycle.store;
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Worker = @import("worker_execution.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        const Authorization = struct {
            authorize: *const fn (registry.ProjectionContext, []const u8) anyerror![]u8,
            payload: []const u8,
            root_request: ?registry.RootWorkspaceRequest,
            residual: bool,

            fn init(
                initial: state.Task,
                pending: occurrence.Occurrence,
                entry: registry.Entry,
                payload: []const u8,
            ) !Authorization {
                const root = pending.work == null and pending.residual == null;
                return .{
                    .authorize = entry.declaration.workspace orelse return error.InvalidArchive,
                    .payload = payload,
                    .root_request = if (root)
                        .{ .request = pending.request_object, .input = initial.input }
                    else
                        null,
                    .residual = pending.residual != null,
                };
            }

            pub fn run(this: Authorization, ctx: registry.ProjectionContext) ![]u8 {
                var scoped = ctx;
                scoped.root_workspace_request = this.root_request;
                return this.authorize(scoped, this.payload);
            }

            fn decode(
                this: Authorization,
                a: std.mem.Allocator,
                bytes: []u8,
            ) !contracts.Decoded(workspace.Authorized) {
                defer a.free(bytes);
                var authorized = try contracts.decodeOwned(workspace.Authorized, a, bytes);
                errdefer authorized.deinit();
                const command = authorized.value.command;
                if (command == .program and command.program == .adopt)
                    return error.ControllerHandoffRequired;
                if (this.residual and !workspaceIsRead(command)) return error.Denied;
                return authorized;
            }
        };
        pub fn authorizeWorkspaceOccurrence(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: occurrence.Occurrence,
            entry: registry.Entry,
            payload: []const u8,
        ) !contracts.Decoded(workspace.Authorized) {
            return authorizeAt(self, a, initial, pending, entry, payload, null);
        }
        pub fn authorizeAt(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            pending: occurrence.Occurrence,
            entry: registry.Entry,
            payload: []const u8,
            missing: ?*bool,
        ) !contracts.Decoded(workspace.Authorized) {
            const operation = try Authorization.init(initial, pending, entry, payload);
            var binding = try authorizationBinding(self, initial, pending);
            binding.missing_membership = missing;
            return operation.decode(a, try store(self).project(
                []u8,
                a,
                self.handlers,
                binding,
                operation,
            ));
        }
        fn authorizationBinding(
            self: *Self,
            initial: state.Task,
            pending: occurrence.Occurrence,
        ) !registry.ProjectionBinding {
            var binding = projectionBinding(self, initial);
            if (pending.workspace_cut) |cut| {
                if (cut == 0 or cut > initial.event_high) return error.InvalidArchive;
                binding.workspace_cut = cut;
            }
            return binding;
        }
        pub fn authorizeArchivedRead(
            self: *Self,
            a: std.mem.Allocator,
            initial: state.Task,
            manifest: *const state.Archive,
            objects: registry.ReadView,
            saved: workspace.ReplyObservation,
        ) !contracts.Decoded(workspace.Authorized) {
            const protocol = @import("horos_data").invocation;
            const Replay = @import("workspace_replay.zig").Operations(Types, Self);
            const ref = @import("../archive.zig").record(manifest.*, .occurrence, saved.id) orelse
                return error.InvalidArchive;
            const bytes = try objects.object(a, ref, std.math.maxInt(usize));
            defer a.free(bytes);
            var pending = try contracts.decodeOwned(occurrence.Occurrence, a, bytes);
            defer pending.deinit();
            try Replay.validateWorkspaceReplyIdentity(initial, pending.value, saved);
            const invoked = try objects.object(a, saved.request, std.math.maxInt(usize));
            defer a.free(invoked);
            var request = try protocol.decode(protocol.Request, a, invoked);
            defer request.deinit();
            const entry =
                try self.handlers.resolve(request.value, request.value.binding.program_identity);
            const scope: storage.Store.ArchiveProjection = .{
                .manifest = manifest,
                .binding = try authorizationBinding(self, initial, pending.value),
                .objects = objects,
            };
            const operation = try Authorization.init(
                initial,
                pending.value,
                entry,
                request.value.binding.payload,
            );
            return operation.decode(a, try scope.project(a, operation));
        }
        pub fn workspaceIsRead(command: wc.Command) bool {
            return switch (command) {
                .program => |p| p != .build and p != .specialize and p != .adopt and
                    p != .derive and p != .validate,
                .work => |w| w == .inspect or w == .collect or w == .wait,
                .context => |c| c == .inspect or c == .expand,
                .placement => false,
            };
        }
        pub fn workspaceCompiles(command: wc.Command) bool {
            return command == .program and (command.program == .build or
                command.program == .derive or command.program == .validate);
        }
        pub fn appendWorkspaceReference(output: *wp.Range, id: state.Digest) !void {
            if (output.total > 1) try output.append(",");
            // Ref's canonical JSON has only a fixed tag and hexadecimal ID.
            try output.append("{\"id\":\"");
            try output.append(&std.fmt.bytesToHex(id, .lower));
            try output.append("\",\"kind\":\"work\"}");
        }
        pub fn workspaceScopeAt(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            watermark: u64,
        ) ![]state.Digest {
            var ids: std.AutoHashMap(state.Digest, void) = .init(a);
            defer ids.deinit();
            var event_arena = std.heap.ArenaAllocator.init(a);
            defer event_arena.deinit();
            var query = try store(self).database.prepare(
                "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
                    "ERE e.task=? AND e.seq<=? ORDER BY e.seq",
                &.{ .{ .blob = &task_id }, .{
                    .integer = std.math.cast(i64, watermark) orelse return error.InvalidArchive,
                } },
            );
            defer query.deinit();
            while (try query.step() == .row) {
                _ = event_arena.reset(.retain_capacity);
                var event_value = try contracts.decodeOwned(
                    state.Event,
                    event_arena.allocator(),
                    try query.bytes(0),
                );
                defer event_value.deinit();
                // Scope follows the same publication facts as historical work
                // observations; display payloads cannot create or hide work.
                for (event_value.value.workspace_publications.items) |item| try ids.put(
                    item.work,
                    {},
                );
            }
            const result = try a.alloc(state.Digest, ids.count());
            var iterator = ids.keyIterator();
            var i: usize = 0;
            while (iterator.next()) |id| : (i += 1) result[i] = id.*;
            std.mem.sort(state.Digest, result, {}, struct {
                fn less(_: void, left: state.Digest, right: state.Digest) bool {
                    return std.mem.order(u8, &left, &right) == .lt;
                }
            }.less);
            return result;
        }
        pub fn workspaceParentStopped(self: *const Self, parent: state.Task) bool {
            return parent.terminal() or parent.cancellation != null or
                if (self.remote_stopped_parent) |id| std.meta.eql(id, parent.id) else false;
        }
        pub fn workspaceInteractionAllowed(
            self: *Self,
            parent_stopped: bool,
            child: workspace.Work,
        ) !bool {
            if (child.terminal()) return false;
            if (child.cancellation == null) return !parent_stopped;
            return !try storage.Cleanup.preempts(store(self), child);
        }
        pub fn workspaceStoppedAt(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            watermark: u64,
        ) !bool {
            if (self.remote_stopped_parent) |id| if (std.meta.eql(id, task_id)) return true;
            var query = try store(self).database.prepare(
                "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
                    "ERE e.task=? AND e.seq<=? ORDER BY e.seq",
                &.{ .{ .blob = &task_id }, .{
                    .integer = std.math.cast(i64, watermark) orelse return error.InvalidArchive,
                } },
            );
            defer query.deinit();
            while (try query.step() == .row) {
                var saved = try contracts.decodeOwned(state.Event, a, try query.bytes(0));
                defer saved.deinit();
                switch (saved.value.kind) {
                    .cancellation_requested, .completed, .failed, .cancelled => return true,
                    else => {},
                }
            }
            return false;
        }
        pub fn workspaceInterruptedAt(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            watermark: u64,
        ) !bool {
            var messages: u64 = 0;
            var cancelled = false;
            var query = try store(self).database.prepare(
                "SELECT o.body FROM events e JOIN objects o ON o.digest=e.body WH" ++
                    "ERE e.task=? AND e.seq<=? ORDER BY e.seq",
                &.{ .{ .blob = &task_id }, .{
                    .integer = std.math.cast(i64, watermark) orelse return error.InvalidArchive,
                } },
            );
            defer query.deinit();
            while (try query.step() == .row) {
                var saved = try contracts.decodeOwned(state.Event, a, try query.bytes(0));
                defer saved.deinit();
                switch (saved.value.kind) {
                    .message_queued => messages = try std.math.add(u64, messages, 1),
                    .message_consumed, .message_not_consumed => messages =
                        std.math.sub(u64, messages, 1) catch return error.InvalidArchive,
                    .cancellation_requested => cancelled = true,
                    else => {},
                }
            }
            return messages != 0 or cancelled;
        }
        pub fn freezeWorkspaceWork(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            ref: wc.Ref,
            retained: bool,
        ) !workspace.WorkObservation {
            var saved = if (retained) try retainedWorkspaceWork(
                self,
                a,
                task_id,
                try wp.identity(ref, .work),
            ) else try self.workspaceWork(a, task_id, try wp.identity(ref, .work));
            defer saved.deinit();
            var work = saved.value;
            if (work.observer) |observer| work.observer =
                try @import("../workspace_observers.zig").copyObserver(a, observer);
            errdefer if (work.observer) |observer|
                @import("../workspace_observers.zig").freeObserver(a, observer);
            work.inputs.items = try a.dupe(state.Reference, work.inputs.items);
            errdefer a.free(work.inputs.items);
            work.runtime_dependencies.items =
                try a.dupe(state.Reference, work.runtime_dependencies.items);
            errdefer a.free(work.runtime_dependencies.items);
            if (work.runtime_trace) |*trace| trace.dependencies.items =
                try a.dupe(state.Reference, trace.dependencies.items);
            errdefer if (work.runtime_trace) |trace| a.free(trace.dependencies.items);
            if (work.outer_operation) |*pending| pending.dependencies.items =
                try a.dupe(state.Reference, pending.dependencies.items);
            errdefer if (work.outer_operation) |pending| a.free(pending.dependencies.items);
            if (work.cancellation) |reason| work.cancellation = .{
                .bytes = try a.dupe(u8, reason.bytes),
            };
            errdefer if (work.cancellation) |reason| a.free(reason.bytes);
            if (work.guard) |guard| work.guard = try copyWorkspaceGuard(a, guard);
            errdefer if (work.guard) |guard| {
                if (guard.failure) |failure| a.free(failure.bytes);
                if (guard.reason) |reason| a.free(reason.bytes);
                if (guard.reference_operation) |reference| a.free(reference.dependencies.items);
            };
            var pending: ?occurrence.Occurrence = null;
            if (work.current_occurrence) |id| {
                var decoded = try Records.read(self, a, .occurrence, id, task_id);
                defer decoded.deinit();
                pending = decoded.value;
            }
            return .{ .work = work, .occurrence = pending };
        }
        pub fn copyWorkspaceGuard(
            a: std.mem.Allocator,
            original: workspace.Guard,
        ) !workspace.Guard {
            var guard = original;
            if (guard.failure) |failure|
                guard.failure = .{ .bytes = try a.dupe(u8, failure.bytes) };
            errdefer if (guard.failure) |failure| a.free(failure.bytes);
            if (guard.reason) |text| guard.reason = .{ .bytes = try a.dupe(u8, text.bytes) };
            errdefer if (guard.reason) |text| a.free(text.bytes);
            if (guard.reference_operation) |*pending|
                pending.dependencies.items =
                    try a.dupe(state.Reference, pending.dependencies.items);
            return guard;
        }
        pub fn workPublication(
            a: std.mem.Allocator,
            observed: workspace.WorkObservation,
        ) !state.WorkPublication {
            const bytes = try contracts.encodeOwned(workspace.WorkObservation, a, observed);
            defer a.free(bytes);
            return publicationOf(observed, storage.digest(bytes));
        }
        pub fn publicationOf(
            observed: workspace.WorkObservation,
            digest: state.Digest,
        ) state.WorkPublication {
            return .{
                .observer = observed.work.observer,
                .work = observed.work.id,
                .execution_revision = observed.work.execution_revision,
                .control_revision = observed.work.control_revision,
                .runtime = observed.work.runtime,
                .realization_revision = observed.work.realization_revision,
                .runtime_capsule = observed.work.runtime_capsule,
                .runtime_trace = observed.work.runtime_trace != null,
                .outer_cursor = observed.work.outer_cursor,
                .guard = observed.work.guard,
                .guest_work = observed.work.guest_work,
                .outer_operation = if (observed.work.outer_operation) |pending|
                    pending.capsule
                else
                    null,
                .checkpoint = observed.work.checkpoint,
                .observation = digest,
                .control = workspace.ControlObservation.from(observed),
            };
        }
        pub fn samePublication(
            a: std.mem.Allocator,
            declared: state.WorkPublication,
            observed: state.WorkPublication,
        ) !bool {
            const left = try contracts.encodeOwned(state.WorkPublication, a, declared);
            defer a.free(left);
            const right = try contracts.encodeOwned(state.WorkPublication, a, observed);
            defer a.free(right);
            return same(left, right);
        }
        pub fn publicationSchedule(value: workspace.ControlObservation) state.Schedule {
            if (value.outcome == .requested)
                return if ((value.cancellation != null and !value.cancellation_applied) or
                    ((value.instrument or value.trial) and !value.port and
                        value.policy.continuation == .owner_scheduled)) .queued else .parked;
            if (value.outcome == .completed or value.outcome == .failed or
                value.outcome == .cancelled)
                return .parked;
            return if (value.cancellation != null or
                (value.policy.continuation == .owner_scheduled and
                    value.policy.stop != .next_slice and
                    (value.outcome != .yielded or
                        value.policy.stop == .terminal))) .queued else .parked;
        }
        pub fn delegatedControl(
            before: workspace.ControlObservation,
            has_outer: bool,
            guard: ?workspace.Guard,
            policy: workspace.RunPolicy,
        ) workspace.ControlObservation {
            var after = before;
            after.policy = policy;
            if (state.Blocker.certification(before.blocker)) {
                after.schedule = .parked;
                return after;
            }
            if (guard) |binding| if (binding.disposition == .diverged) {
                after.schedule = .parked;
                return after;
            };
            if (!has_outer and before.delivery == .not_sent and (before.instrument or
                before.trial)) after.delivery = .ready;
            const cancel_ready = before.cancellation != null and !before.cancellation_applied and
                @import("turn_verdict.zig").deliveryCanCancel(after.delivery);
            const runnable = has_outer or
                after.delivery == null or
                after.delivery == .settled_reply or
                after.delivery == .captured or
                (after.delivery == .ready and (before.instrument or before.trial)) or cancel_ready;
            after.schedule =
                if (policy.continuation == .explicit_only) .parked else if (after.delivery ==
                .dispatching) .active else if (runnable) .queued else .parked;
            return after;
        }
        pub fn delegate(
            prior: workspace.WorkObservation,
            policy: workspace.RunPolicy,
        ) @import("work_continuation.zig").Next {
            const Next = @import("work_continuation.zig").Next;
            const control = delegatedControl(
                .from(prior),
                prior.work.outer_operation != null,
                prior.work.guard,
                policy,
            );
            return Next.delegated(prior, control);
        }
    };
}
