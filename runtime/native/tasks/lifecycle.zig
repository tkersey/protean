const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const storage = @import("../store.zig");
const Namespace = @import("../namespace.zig").Namespace;
const Realizations = @import("../realization.zig").Realizations;
const evaluator = @import("protean_evaluator");
const kosmos = @import("kosmos");
const registry = @import("../registry.zig");
const discovery = @import("../discovery.zig");
const task_types = @import("types.zig");
const workspace = @import("../workspace_state.zig");
const certification = @import("../certification.zig");
const Profile = task_types.Profile;
const same = task_types.same;

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const Cancellation = @import("cancellation.zig").Operations(Types, Self);
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Refusals = @import("turn_verdict.zig").Operations(Types, Self);
        const Transport = @import("placement_transport.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Execution = @import("workspace_execution.zig").Operations(Types, Self);
        const Recovery = @import("work_recovery.zig").Operations(Types, Self);
        const compatible = Controller.compatible;
        const controllerRuntime = Controller.controllerRuntime;
        const event = Records.event;
        const persist = Records.persist;
        const recover = Recovery.recover;
        const recoverControllerResiduals = Recovery.recoverControllerResiduals;
        const recoverPlacementFiles = Transport.recoverPlacementFiles;
        const recoverWorkspace = Recovery.recoverWorkspace;
        const retainRootOperation = Controller.retainRootOperation;
        const rootImage = Controller.rootImage;
        const rootOperation = Controller.rootOperation;
        const rootProvenance = Controller.rootProvenance;
        const rootResident = Controller.rootResident;
        const task = Tasks.task;
        const validateRootOperation = Controller.validateRootOperation;
        fn initResidents(
            a: std.mem.Allocator,
            profile: Profile,
            image: storage.Content,
        ) !*task_types.Residents {
            const residents = try a.create(task_types.Residents);
            errdefer a.destroy(residents);
            const roots = if (profile.roots) |supplied| roots: {
                if (supplied.origin(.{
                    .digest = image.reference.digest,
                    .bytes = image.reference.bytes,
                }, null) != .program) return error.InvalidAssets;
                break :roots supplied;
            } else try evaluator.Roots.openDefault(a, image);
            residents.* = .{
                .allocator = a,
                .profile = profile,
                .roots = roots,
                .preparations = .init(a),
            };
            return residents;
        }
        pub fn init(
            a: std.mem.Allocator,
            io: std.Io,
            namespace: *Namespace,
            assets: discovery.Assets,
            application: *const discovery.Application,
            handlers: registry.Registry,
            profile: Profile,
        ) !Self {
            try profile.validate();
            if (!application.borrows(assets)) return error.InvalidAssets;
            const profile_objects = try task_types.ProfileObjects.init(a, profile);
            errdefer a.free(profile_objects.resources);
            const residents = try initResidents(a, profile, application.image);
            errdefer a.destroy(residents);
            errdefer residents.preparations.close();
            const roots = residents.roots;
            var self: Self = .{
                .residents = residents,
                .attempts = &residents.attempts,
                .runnable = &residents.runnable,
                .allocator = a,
                .io = io,
                .namespace = namespace,
                .assets = assets,
                .application = application,
                .handlers = handlers,
                .profile = &residents.profile,
                .profile_objects = profile_objects,
                .roots = roots,
                .owns_roots = profile.roots == null,
                .preparations = &residents.preparations,
            };
            errdefer if (self.owns_roots) self.roots.close() catch |err| {
                std.log.err("unpublished program cleanup failed: {s}", .{@errorName(err)});
            };
            self.realizations = try Realizations.create(a, io, roots.reaper());
            errdefer self.realizations.destroy(a);
            try namespace.barrier();
            _ = try store(&self).auditRetention(handlers, application.image_identity);
            const certifier = try a.create(certification.Owner);
            errdefer a.destroy(certifier);
            certifier.* = try .init(
                a,
                namespace,
                kosmos.recordingHost(roots.host()),
                io,
                profile.certification_hold,
            );
            errdefer certifier.abandon();
            try certifier.registerResident(roots.source());
            self.certifier = certifier;
            try io.randomSecure(&self.owner_epoch);
            try recover(&self, a, null);
            try recoverWorkspace(&self, a);
            try recoverControllerResiduals(&self, a, null);
            try recoverPlacementFiles(&self, a);
            try store(&self).installAttemptIndex();
            try self.attempts.reserve(self.allocator);
            namespace.services.attach(residents, self.owner_epoch);
            return self;
        }
        pub fn store(self: *Self) *storage.Store {
            return &self.namespace.store;
        }
        pub fn allowed(self: *Self) !void {
            if (self.profile.authority.revoked or !self.profile.authority.disclosure)
                return error.Denied;
            if (store(self).fenced) return error.StorageUnavailable;
        }
        pub fn placementSite(self: *Self) !@import("../placement.zig").Site {
            const configured = self.profile.placement orelse return error.UnsupportedCapability;
            return .{
                .key = configured.signing_key.public_key.toBytes(),
                .namespace = self.namespace.identity,
            };
        }
        pub fn requireCustody(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work_id: ?state.Digest,
        ) !void {
            // Historical validation may project an existing receipt, but its
            // replay guard forbids executing a missing operation.
            if (self.workspace_replay != null) return;
            if (try @import("../placement_journal.zig").custody(
                store(self),
                a,
                .{ .task = task_id, .work = work_id },
            )) |saved| {
                var current = saved;
                defer current.deinit();
                if (self.profile.placement == null) return error.CustodyNotLocal;
                try current.value.requireLocal(try placementSite(self));
            } else if (!try store(self).locallyAdmitted(task_id)) {
                return error.CustodyNotLocal;
            }
        }
        pub fn hasLocalCustody(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work_id: ?state.Digest,
        ) !bool {
            requireCustody(self, a, task_id, work_id) catch |err| {
                if (err == error.CustodyNotLocal) return false;
                return err;
            };
            return true;
        }
        pub fn hasFrozenCustody(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work_id: ?state.Digest,
        ) !bool {
            if (self.profile.placement == null) return false;
            var saved = try @import("../placement_journal.zig").custody(store(self), a, .{
                .task = task_id,
                .work = work_id,
            }) orelse return false;
            defer saved.deinit();
            return saved.value.phase == .frozen and std.meta.eql(
                saved.value.owner,
                try placementSite(self),
            );
        }
        pub fn createCustody(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work_id: ?state.Digest,
        ) !void {
            if (self.profile.placement == null) return;
            const custody = try initialCustody(
                self,
                a,
                .{ .task = task_id, .work = work_id },
                try placementSite(self),
            );
            try @import("../placement_journal.zig").putCustody(store(self), a, custody);
        }
        pub fn initialCustody(
            self: *Self,
            a: std.mem.Allocator,
            subject: @import("../placement.zig").Subject,
            site: @import("../placement.zig").Site,
        ) !@import("../placement.zig").Custody {
            const p = @import("../placement.zig");
            var custody = p.Custody.initial(subject, site);
            if (subject.work == null) {
                var parent = try task(self, a, subject.task);
                defer parent.deinit();
                custody.epoch = parent.value.controller_epoch;
            }
            return custody;
        }
        pub fn retire(self: *Self, a: std.mem.Allocator) !void {
            _ = try displace(self, a, .retire);
        }
        pub fn shelve(self: *Self, a: std.mem.Allocator) !void {
            _ = try displace(self, a, .shelve);
        }
        const Disposition = enum { retire, shelve };
        pub fn displaceFor(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            disposition: Disposition,
        ) !void {
            if (try displace(self, a, disposition)) try Refusals.refreshParent(self, a, parent);
        }
        pub fn yieldController(
            self: *Self,
            a: std.mem.Allocator,
            subject: workspace.Subject,
        ) !bool {
            const local = self.residents;
            defer self.residents = local;
            var next = self.namespace.services.first;
            while (next) |pool| : (next = pool.next) {
                if (pool == local) continue;
                const active = pool.active orelse continue;
                if (active.subject != .root and active.subject != .residual) continue;
                if (!task_types.owns(active, subject)) continue;
                self.residents = pool;
                if (try retainActive(self, a)) return true;
                try endActive(self, .retire);
            }
            return false;
        }
        pub fn retireAll(self: *Self, a: std.mem.Allocator) !void {
            try retire(self, a);
            while (self.residents.count != 0) try retireParked(self, self.residents.count - 1);
        }
        pub fn retireOwned(
            self: *Self,
            a: std.mem.Allocator,
            subject: workspace.Subject,
            comptime matches: fn (task_types.Active, workspace.Subject) bool,
        ) !void {
            if (self.residents.active) |active| if (matches(active, subject)) try retire(self, a);
            var index: usize = 0;
            while (index < self.residents.count) {
                if (matches(self.residents.entries[index].active, subject)) {
                    try retireParked(self, index);
                } else index += 1;
            }
        }
        fn retireParked(self: *Self, index: usize) !void {
            const active = self.residents.entries[index].active;
            const discard = store(self).fenced or active.turn != null;
            try endParked(self, index, if (discard) .discard else .retire);
        }
        fn endParked(self: *Self, index: usize, teardown: evaluator.Teardown) !void {
            const parked = self.residents.entries[index].active;
            std.debug.assert(parked.root_control == null);
            self.scheduling.resident_releases +|= 1;
            parked.driver.end(teardown) catch |err| {
                if (parked.driver.live()) return err;
                if (parked.turn) |turn| self.residents.allocator.free(turn.control);
                _ = self.residents.take(index);
                parked.driver.reap(self.residents.roots.reaper());
                self.namespace.fence();
                return err;
            };
            if (parked.turn) |turn| self.residents.allocator.free(turn.control);
            _ = self.residents.take(index);
            try parked.driver.destroy();
        }
        pub fn displace(self: *Self, a: std.mem.Allocator, disposition: Disposition) !bool {
            const active = self.residents.active orelse return false;
            if ((disposition == .retire and active.turn == null) or
                active.subject != .work or self.residents.limit < 2)
                return releaseActive(self, a, .retire);
            std.debug.assert(self.residents.limit <= task_types.resident_capacity);
            if (self.residents.count + 1 >= self.residents.limit)
                try retireParked(self, self.residents.victim());
            self.residents.push(active);
            self.residents.active = null;
            return false;
        }
        pub fn focus(
            self: *Self,
            a: std.mem.Allocator,
            subject: workspace.Subject,
            parent: ?*state.Task,
        ) !void {
            var changed = try selectResident(self, a, subject);
            if (self.residents.active) |active| {
                const reopen = switch (active.driver) {
                    inline else => |driver| driver.needsReopen(),
                };
                if (reopen or try progressFenced(self, active)) {
                    if (reopen or active.subject == .root) {
                        changed = try displace(self, a, .retire) or changed;
                    } else try endActive(self, .discard);
                }
            }
            if (changed) if (parent) |current| try Refusals.refreshParent(self, a, current);
        }
        fn progressFenced(self: *Self, active: task_types.Active) !bool {
            const pair = (try active.driver.progressPair()) orelse return false;
            const owner = self.certifier orelse return false;
            return owner.fenced(pair);
        }
        fn selectResident(self: *Self, a: std.mem.Allocator, subject: workspace.Subject) !bool {
            if (self.residents.active) |active| if (task_types.owns(active, subject)) return false;
            const index = self.residents.owner(subject) orelse return displace(self, a, .shelve);
            const recalled = self.residents.take(index);
            errdefer self.residents.push(recalled);
            const changed = try displace(self, a, .shelve);
            std.debug.assert(self.residents.active == null);
            self.residents.active = recalled;
            return changed;
        }
        pub fn readyForTurn(
            self: *Self,
            active: task_types.Active,
            floor: ?u64,
            traced: bool,
        ) !bool {
            if (!active.driver.work.readyAt(floor)) return false;
            if (!traced) return true;
            const owner = self.certifier orelse return true;
            return !try owner.currentHold(active.task);
        }
        pub fn install(self: *Self, active: task_types.Active) void {
            std.debug.assert(self.residents.active == null);
            switch (active.driver) {
                inline else => |driver| driver.bindFence(self.namespace, fenceNamespace),
            }
            self.scheduling.resident_opens +|= 1;
            self.residents.active = active;
        }
        fn fenceNamespace(context: *anyopaque) void {
            const namespace: *Namespace = @ptrCast(@alignCast(context));
            namespace.fence();
        }
        pub fn release(self: *Self, a: std.mem.Allocator, ending: task_types.Release) !void {
            _ = try releaseActive(self, a, ending);
        }
        fn releaseActive(self: *Self, a: std.mem.Allocator, ending: task_types.Release) !bool {
            if (store(self).fenced) {
                try endActive(self, .fenced_retire);
                return false;
            }
            if (ending == .retire and try retainActive(self, a)) return true;
            try endActive(self, switch (ending) {
                .retire => .retire,
                .close => .close,
            });
            return false;
        }
        pub fn retainActive(self: *Self, a: std.mem.Allocator) !bool {
            return try retainStep(self, a) != null;
        }
        fn retainStep(self: *Self, a: std.mem.Allocator) !?task_types.Step {
            const held = self.residents.active orelse return null;
            const bytes = held.root_control orelse return null;
            var control = try contracts.decodeOwned(data.invocation.Control, a, bytes);
            defer control.deinit();
            const cancel = control.value == .cancel;
            const refused = try retainRootOperation(self, a) orelse return null;
            const outcome = try Refusals.refuseCut(self, a, subjectOf(held), refused, cancel, .{});
            return outcome.step;
        }
        pub fn endActive(self: *Self, teardown: evaluator.Teardown) !void {
            const active = self.residents.active.?;
            self.scheduling.resident_releases +|= 1;
            active.driver.end(teardown) catch |err| {
                if (active.driver.live()) return err;
                active.driver.reap(self.residents.roots.reaper());
                freeActive(self);
                self.namespace.fence();
                return err;
            };
            try destroyActive(self);
        }
        fn subjectOf(active: task_types.Active) workspace.Subject {
            return switch (active.subject) {
                .root, .preparation => .{ .task = active.task },
                .work => |id| .{ .task = active.task, .work = id },
                .residual => |id| .{ .task = active.task, .residual = id },
            };
        }
        pub fn destroyActive(self: *Self) !void {
            const active = self.residents.active.?;
            try active.driver.destroy();
            freeActive(self);
        }
        fn freeActive(self: *Self) void {
            const active = self.residents.active.?;
            if (active.root_control) |bytes| self.residents.allocator.free(bytes);
            if (active.turn) |turn| self.residents.allocator.free(turn.control);
            self.residents.active = null;
        }
        pub fn dropResidualTurn(self: *Self, task_id: state.TaskId, id: state.Digest) !void {
            const local = self.residents;
            defer self.residents = local;
            const subject: workspace.Subject = .{ .task = task_id, .residual = id };
            var next = self.namespace.services.first;
            while (next) |pool| : (next = pool.next) {
                const active = pool.active orelse continue;
                if (active.root_control == null or !task_types.owns(active, subject)) continue;
                self.residents = pool;
                try endActive(self, .discard);
            }
        }
        pub fn dropTurn(self: *Self, subject: workspace.Subject) !void {
            const local = self.residents;
            defer self.residents = local;
            var next = self.namespace.services.first;
            while (next) |pool| : (next = pool.next) {
                self.residents = pool;
                const held = if (pool.active) |active|
                    (active.turn != null or active.root_control != null) and
                        task_types.owns(active, subject)
                else
                    false;
                if (held) {
                    try endActive(self, .discard);
                } else if (pool.owner(subject)) |index| {
                    if (pool.entries[index].active.turn != null) try retireParked(self, index);
                }
            }
        }
        fn hasSlotKey(
            items: []const ?state.OpenAttempt,
            key: evaluator.AttemptKey,
        ) bool {
            for (items) |slot| {
                const open = slot orelse continue;
                if (contracts.eql(open.key, key)) return true;
            }
            return false;
        }
        fn displacedAttempt(
            active: task_types.Active,
            before: []const ?state.OpenAttempt,
            after: []const ?state.OpenAttempt,
        ) bool {
            if (!active.driver.attemptOpen()) return false;
            const key = active.driver.slotKey() orelse return false;
            return hasSlotKey(before, key) and !hasSlotKey(after, key);
        }
        pub fn discardDisplaced(
            self: *Self,
            subject: workspace.Subject,
            before: []const ?state.OpenAttempt,
            after: []const ?state.OpenAttempt,
        ) !void {
            const local = self.residents;
            defer self.residents = local;
            var next = self.namespace.services.first;
            while (next) |pool| : (next = pool.next) {
                self.residents = pool;
                if (pool.active) |active| if (task_types.owns(active, subject) and
                    displacedAttempt(active, before, after)) try endActive(self, .discard);
                if (pool.owner(subject)) |index| if (displacedAttempt(
                    pool.entries[index].active,
                    before,
                    after,
                )) try endParked(self, index, .discard);
            }
        }
        pub fn discardSubject(self: *Self, subject: workspace.Subject) !void {
            const local = self.residents;
            defer self.residents = local;
            var next = self.namespace.services.first;
            while (next) |pool| : (next = pool.next) {
                self.residents = pool;
                if (pool.active) |active| if (task_types.owns(active, subject))
                    try endActive(self, .discard);
                if (pool.owner(subject)) |index| try endParked(self, index, .discard);
            }
        }
        pub fn resident(self: *Self, a: std.mem.Allocator, parent: *state.Task) !*evaluator.Root {
            return switch (try acquireRoot(self, a, parent, .realization)) {
                .ready => |root| root,
                .refused => error.GuestCutUnavailable,
            };
        }
        const RootAcquisition = union(enum) { ready: *evaluator.Root, refused: task_types.Step };
        pub fn acquireRootTurn(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
        ) !RootAcquisition {
            return acquireRoot(self, a, parent, .turn);
        }
        fn acquireRoot(
            self: *Self,
            a: std.mem.Allocator,
            parent: *state.Task,
            use: enum { turn, realization },
        ) !RootAcquisition {
            try compatible(self, parent.*);
            const changed = try selectResident(self, a, .{ .task = parent.id });
            const acquired = try selectedRoot(self, a, parent.*);
            if (acquired == .refused or !changed) return acquired;
            try Refusals.refreshParent(self, a, parent);
            if (use == .turn and
                (parent.schedule == .parked or parent.blocker == .publication_refused))
            {
                try endActive(self, .discard);
                return .{ .refused = .waiting };
            }
            return acquired;
        }
        fn selectedRoot(self: *Self, a: std.mem.Allocator, value: state.Task) !RootAcquisition {
            if (self.residents.active) |active| {
                if (reusableRoot(active, value) and !active.driver.root.needsReopen() and
                    !try progressFenced(self, active)) return .{ .ready = active.driver.root };
                if (try retainStep(self, a)) |step| return .{ .refused = step };
                try endActive(self, .retire);
            }
            const root = try restartFenced(self, a, value) orelse try openRoot(self, a, value);
            return .{ .ready = root };
        }
        fn restartFenced(self: *Self, a: std.mem.Allocator, value: state.Task) !?*evaluator.Root {
            var saved = try rootOperation(self, a, value) orelse return null;
            defer saved.deinit();
            const operation = saved.value.pending orelse return null;
            if (!try Refusals.fencedOperation(self, operation)) return null;
            return try restartRetained(self, a, value, saved.value, null);
        }
        fn reusableRoot(active: task_types.Active, value: state.Task) bool {
            return active.subject == .root and same(&active.task, &value.id) and
                active.execution_revision == value.execution_revision and
                active.realization_revision == value.realization_revision;
        }
        fn restoreRootCapsule(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            pending: state.RootOperation,
            operation_value: state.OuterOperation,
            root_control: []const u8,
        ) !*evaluator.Root {
            const cut_ready = try validateRootOperation(self, a, value, pending);
            const bytes = try store(self).object(a, operation_value.capsule, null);
            defer a.free(bytes);
            var control = try contracts.decodeOwned(data.invocation.Control, a, root_control);
            defer control.deinit();
            const Owner = struct {
                task: state.Task,
                reference: state.Reference,
                fn claim(
                    context: *anyopaque,
                    ref: kosmos.Capsule.Reference,
                    record_value: kosmos.Capsule.Record,
                    _: kosmos.Capsule.Reference,
                ) kosmos.Capsule.ClaimError!void {
                    const owner: *@This() = @ptrCast(@alignCast(context));
                    if (!std.meta.eql(
                        ref.digest,
                        owner.reference.digest,
                    ) or ref.bytes != owner.reference.bytes or
                        !std.meta.eql(
                            record_value.provenance,
                            rootProvenance(owner.task),
                        )) return error.UnauthorizedCapsule;
                }
            };
            var owner: Owner = .{ .task = value, .reference = operation_value.capsule };
            const ref = try rootImage(self, a, value);
            const runtime = try controllerRuntime(self, a, value.id, ref, value.controller_runtime);
            defer @import("types.zig").releaseRuntime(self.recordingHost(), runtime);
            const image = try store(self).objectContent(a, ref, null);
            defer a.free(image.bytes);
            const attempt = try openAttempt(self, a, operation_value.attempt);
            defer if (attempt) |held| a.free(held.record);
            const pending_drop = if (attempt == null)
                if (self.certifier) |cert| try cert.pendingDrop(.{ .task = value.id }) else null
            else
                null;
            const omission = if (attempt != null)
                null
            else
                certification.Owner.restoreOmission(
                    operation_value.droppedOmission(),
                    operation_value.resumeOmission(),
                    pending_drop,
                );
            const revision = try std.math.add(u64, value.execution_revision, 1);
            return self.roots.restore(
                self.allocator,
                value.id,
                image,
                runtime,
                bytes,
                .{ .context = &owner, .claim = Owner.claim },
                .{
                    .control = control.value,
                    .origin = operation_value.origin,
                    .origin_checkpoint = .{
                        .digest = value.checkpoint.digest,
                        .bytes = value.checkpoint.bytes,
                    },
                    .quantum = operation_value.guest_quantum,
                    .cut_ready = cut_ready,
                    .omission = omission,
                    .attempt = attempt,
                },
                self.execution(.{ .task = value.id }, revision),
            );
        }
        fn openRoot(self: *Self, a: std.mem.Allocator, value: state.Task) !*evaluator.Root {
            std.debug.assert(self.residents.active == null);
            var pending = try rootOperation(self, a, value);
            defer if (pending) |*saved| saved.deinit();
            const operation = if (pending) |saved| saved.value.pending else null;
            const root_control = if (operation) |held|
                try store(self).object(self.allocator, held.control, null)
            else
                null;
            errdefer if (root_control) |bytes| self.allocator.free(bytes);
            const root = if (operation) |operation_value|
                try restoreRootCapsule(
                    self,
                    a,
                    value,
                    pending.?.value,
                    operation_value,
                    root_control.?,
                )
            else restored: {
                const checkpoint = try store(self).object(a, value.checkpoint, null);
                defer a.free(checkpoint);
                const floor = if (pending) |saved| saved.value.floor orelse 0 else 0;
                break :restored try rootResident(self, a, value, .{ .state = checkpoint }, floor);
            };
            install(self, .{
                .task = value.id,
                .execution_revision = value.execution_revision,
                .realization_revision = value.realization_revision,
                .driver = .{ .root = root },
                .root_control = root_control,
            });
            if (operation) |operation_value| {
                self.residents.active.?.root_quantum = operation_value.guest_quantum;
                self.residents.active.?.outer_operation = operation_value.capsule;
            } else if (self.certifier) |owner| {
                if (try owner.pendingDrop(.{ .task = value.id })) |drop| {
                    errdefer endActive(self, .discard) catch self.namespace.fence();
                    try root.carryDropped(drop);
                }
            }
            return root;
        }
        pub fn openAttempt(
            self: *Self,
            a: std.mem.Allocator,
            saved: ?state.OpenAttempt,
        ) !?evaluator.Attempt {
            const open = saved orelse return null;
            const owner = self.certifier orelse return null;
            return try owner.reopen(a, open);
        }
        fn persistRootRestart(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            row: state.RootOperation,
            pending: ?state.OuterOperation,
            floor: ?u64,
            dropped: ?evaluator.Omission,
        ) !void {
            try store(self).begin();
            defer store(self).rollback();
            if (dropped) |report| if (self.certifier) |owner| try owner.stagePendingDropScoped(
                .{ .task = value.id },
                report,
                .forTask(value, false),
            );
            try Controller.putRootOperation(self, a, .{
                .id = Controller.rootIdentity(value.id),
                .task = value.id,
                .execution_revision = value.execution_revision,
                .pending = pending,
                .cut = row.cut,
                .floor = floor,
            });
            try self.namespace.commit("controller.outer-restart");
        }
        fn startRestartedRoot(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            control: data.invocation.Control,
            quantum: u64,
            floor: u64,
            dropped: ?evaluator.Omission,
        ) !*evaluator.Root {
            const checkpoint = try store(self).object(a, value.checkpoint, null);
            defer a.free(checkpoint);
            const root = try rootResident(self, a, value, .{ .state = checkpoint }, floor);
            install(self, .{
                .task = value.id,
                .execution_revision = value.execution_revision,
                .realization_revision = value.realization_revision,
                .driver = .{ .root = root },
            });
            errdefer endActive(self, .discard) catch self.namespace.fence();
            if (dropped) |report| try root.carryDropped(report);
            try root.begin(.{ .control = control, .quantum = quantum });
            return root;
        }
        pub fn restartRetained(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            row: state.RootOperation,
            live_dropped: ?evaluator.Omission,
        ) !*evaluator.Root {
            std.debug.assert(self.residents.active == null);
            const operation = row.pending orelse return error.CorruptState;
            const floor = try Refusals.floorOf(self, a, row.floor, row.pending);
            if (operation.guest_quantum > @import("../root_turns.zig").guest_quantum)
                return error.InvalidArchive;
            const root_control = try store(self).object(self.allocator, operation.control, null);
            errdefer self.allocator.free(root_control);
            var control = try contracts.decodeOwned(data.invocation.Control, a, root_control);
            defer control.deinit();
            const persisted = operation.droppedOmission();
            const stored = if (live_dropped == null and persisted == null)
                if (self.certifier) |owner| try owner.pendingDrop(.{ .task = value.id }) else null
            else
                null;
            const dropped = live_dropped orelse persisted orelse stored;
            const keep_control = row.cut != null and
                try Refusals.cancellationTakesOver(self, a, value, control.value, operation);
            if (dropped == null and !keep_control) {
                try persistRootRestart(self, a, value, row, null, floor, null);
            } else if (dropped != null and persisted == null) {
                var updated = operation;
                updated.attempt = null;
                updated.omission = dropped;
                try persistRootRestart(self, a, value, row, updated, row.floor, dropped);
            } else if (dropped != null) if (self.certifier) |owner| {
                try owner.persistPendingDropScoped(
                    .{ .task = value.id },
                    dropped.?,
                    .forTask(value, false),
                );
            };
            const root = try startRestartedRoot(
                self,
                a,
                value,
                control.value,
                operation.guest_quantum,
                floor orelse 0,
                dropped,
            );
            self.residents.active.?.root_control = root_control;
            self.residents.active.?.root_quantum = operation.guest_quantum;
            return root;
        }
        pub fn close(self: *Self, a: std.mem.Allocator) !void {
            if (!self.attempts.idle() or self.session_attached) return error.Busy;
            try Execution.flushTurns(self, a, null);
            if (!store(self).fenced) {
                try self.namespace.barrier();
                for (self.owned.items) |id|
                    _ = try Cancellation.interruptQueuedRecoveries(self, a, id, .close);
            }
            self.realizations.stop();
            if (self.placement_job) |job| {
                job.job.deinit();
                self.placement_job = null;
            }
            self.placement_peers.deinit(self.allocator);
            self.placement_notices.deinit(self.allocator);
            try retireAll(self, a);
            self.runnable.clearPreparations();
            try self.roots.reaper().drain();
            self.rechecks.deinit(self.allocator, self.recordingHost());
            self.runtime_cache.release(self.recordingHost());
            if (self.certifier) |owner| {
                defer {
                    self.allocator.destroy(owner);
                    self.certifier = null;
                }
                try owner.deinit();
            }
            if (self.owns_roots) try self.roots.close();
            self.runnable.deinit(self.allocator);
            self.placement_pending.deinit(self.allocator);
            self.shutdown_pending.deinit(self.allocator);
            self.owned.deinit(self.allocator);
            self.checked_workspace_programs.deinit(self.allocator);
            self.checked_workspace_runtimes.deinit(self.allocator);
            self.runtime_cache.families.deinit(self.allocator);
            self.namespace.services.detach(self.residents);
            self.residents.recoveries.deinit(self.allocator);
            self.attempts.deinit(self.allocator);
            self.preparations.close();
            self.allocator.destroy(self.residents);
            self.realizations.destroy(self.allocator);
            self.allocator.free(self.profile_objects.resources);
            self.* = undefined;
        }
        pub fn park(self: *Self, a: std.mem.Allocator) !void {
            try Execution.flushTurns(self, a, null);
            try self.namespace.barrier();
            if (!self.attempts.idle()) return error.Busy;
            for (self.owned.items) |id| {
                // Host suspension drops volatile ownership, not the child's
                // admitted scheduling intent. Explicit task resume restores
                // eligible children; a controller work.park remains durable.
                const local = try hasLocalCustody(self, a, id, null);
                const frozen = !local and try hasFrozenCustody(self, a, id, null);
                if (!local and !frozen) continue;
                const recovery = try Cancellation.interruptQueuedRecoveries(self, a, id, .park);
                if (recovery == .peer_root or self.namespace.services.find(.{ .task = id }) != null)
                    continue;
                _ = try yieldController(self, a, .{ .task = id });
                if (frozen) continue;
                var decoded = try task(self, a, id);
                defer decoded.deinit();
                var value = decoded.value;
                if (value.terminal() or value.schedule == .parked) continue;
                const previous = value.revision;
                value.revision = try std.math.add(u64, previous, 1);
                value.schedule = .parked;
                try store(self).begin();
                defer store(self).rollback();
                try event(self, &value, .parked, "{}");
                try persist(self, a, value, previous, "task.park", .preserve);
                const Scheduling = @import("scheduling.zig").Operations(Types, Self);
                Scheduling.removeRoot(self, id);
            }
            self.realizations.stop();
            self.preparations.abandon();
            if (self.placement_job) |job| {
                job.job.deinit();
                self.placement_job = null;
            }
            self.placement_peers.deinit(self.allocator);
            self.placement_notices.deinit(self.allocator);
            self.placement_pending.clearRetainingCapacity();
            self.residents.freeze_wait = null;
            self.rechecks.clear(self.allocator, self.recordingHost());
            @import("scheduling.zig").Operations(Types, Self).parkAll(self);
            try retireAll(self, a);
        }
    };
}
