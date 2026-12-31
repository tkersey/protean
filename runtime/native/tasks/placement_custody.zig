const std = @import("std");
const contracts = @import("protean_contracts");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const storage = @import("../store.zig");
const kosmos = @import("kosmos");
const workspace = @import("../workspace_state.zig");
const archive_api = @import("../archive.zig");
const task_types = @import("types.zig");
const SelectedRuntime = task_types.SelectedRuntime;
const Active = task_types.Active;

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const allowed = Lifecycle.allowed;
        const compatible = Controller.compatible;
        const compilerReference = Compiler.compilerReference;
        const delegationCurrent = Execution.delegationCurrent;
        const initialCustody = Lifecycle.initialCustody;
        const placementDirectory = Transport.placementDirectory;
        const placementPeer = Transport.placementPeer;
        const placementSite = Lifecycle.placementSite;
        const prepareCompilerFacts = Compiler.prepareCompilerFacts;
        const record = Records.record;
        const requireMovableControllerDependency = Observers.requireMovableControllerDependency;
        const requireObserverMobility = Observers.requireObserverMobility;
        const retirePlacementFiles = Transport.retirePlacementFiles;
        const rootImage = Controller.rootImage;
        const rootOperation = Controller.rootOperation;
        const store = Lifecycle.store;
        const validateArchiveAdmissions = Occurrences.validateArchiveAdmissions;
        const validateWorkspaceArchive = Snapshots.validateWorkspaceArchive;
        const workspaceIds = Recovery.workspaceIds;
        const workspaceRuntimeMetadata = Programs.workspaceRuntimeMetadata;
        const Occurrences = @import("archive_occurrences.zig").Operations(Types, Self);
        const Compiler = @import("compiler_preparation.zig").Operations(Types, Self);
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const PlacementControl = @import("placement_control.zig").Operations(Types, Self);
        const Transport = @import("placement_transport.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Recovery = @import("work_recovery.zig").Operations(Types, Self);
        const Execution = @import("workspace_execution.zig").Operations(Types, Self);
        const Observers = @import("workspace_observers.zig").Operations(Types, Self);
        const Programs = @import("workspace_programs.zig").Operations(Types, Self);
        const Snapshots = @import("workspace_snapshots.zig").Operations(Types, Self);
        pub fn placementCompatibility(
            self: *Self,
            a: std.mem.Allocator,
            subject: @import("../placement.zig").Subject,
        ) !@import("../placement.zig").Compatibility {
            var parent = try self.task(a, subject.task);
            defer parent.deinit();
            try requireObserverMobility(self, a, parent.value, subject.work);
            // Compatibility belongs to the admitted artifact. Inspecting it
            // must not restore execution or acquire a publication obligation.
            var selected: ?SelectedRuntime = null;
            defer if (selected) |*runtime| runtime.deinit();
            if (subject.work) |id| {
                var child = try self.workspaceWork(a, subject.task, id);
                defer child.deinit();
                if (child.value.guard != null) return error.GuardedMobilityUnsupported;
                if (child.value.runtime) |ref| {
                    selected = try workspaceRuntimeMetadata(
                        self,
                        a,
                        subject.task,
                        ref.digest,
                        child.value.program,
                    );
                    const selection = try workspace.runtimeSelection(a, selected.?.record.value);
                    if (!contracts.eql(ref, selection)) return error.InvalidRuntime;
                }
            } else if (parent.value.controller_runtime) |ref| {
                selected = try workspaceRuntimeMetadata(self, a, subject.task, ref.digest, null);
                var program =
                    try self.workspaceProgram(a, subject.task, selected.?.record.value.program);
                defer program.deinit();
                const selection = try workspace.runtimeSelection(a, selected.?.record.value);
                const guest = try rootImage(self, a, parent.value);
                if (!contracts.eql(ref, selection) or !contracts.eql(
                    guest,
                    program.value.description.image,
                )) return error.InvalidRuntime;
            }
            const manifest = if (selected) |runtime|
                try runtime.host.runtimeManifest(runtime.admitted, a)
            else packaged: {
                const host = self.recordingHost();
                const runtime = try self.roots.retainRuntime();
                defer task_types.releaseRuntime(host, runtime);
                break :packaged try host.runtimeManifest(runtime, a);
            };
            defer a.free(manifest.text);
            const validation = if (selected) |runtime| runtime.record.value.validation else null;
            const root = if (validation) |fact| fact.root else if (selected != null and
                manifest.guest == null) selected.?.record.value.artifact.digest else null;
            const default_checker = kosmos.Compiler.checker_identity;
            const checker = if (validation) |fact| fact.checker.bytes else default_checker;
            return .{
                .base = storage.digest(manifest.requirements.base),
                .admission = storage.digest(manifest.requirements.admission),
                .bridge = storage.digest(manifest.requirements.bridge),
                .semantics = manifest.source,
                .private_state = storage.digest(kosmos.Capsule.identity),
                .semantic_root = root,
                .semantic_checker = if (root != null) storage.digest(checker) else null,
            };
        }
        pub fn placementCut(
            self: *Self,
            a: std.mem.Allocator,
            subject: @import("../placement.zig").Subject,
        ) !@import("../placement.zig").Cut {
            var parent = try self.task(a, subject.task);
            defer parent.deinit();
            return currentCut(self, a, &parent, subject.work);
        }
        fn currentCut(
            self: *Self,
            a: std.mem.Allocator,
            parent: *contracts.Decoded(state.Task),
            work: ?state.Digest,
        ) !@import("../placement.zig").Cut {
            if (work == null) try retainController(self, a, parent, .placement);
            return storedCut(self, a, parent.value, work);
        }
        pub fn retainController(
            self: *Self,
            a: std.mem.Allocator,
            parent: *contracts.Decoded(state.Task),
            boundary: enum { placement, checkpoint },
        ) !void {
            const local = self.residents;
            defer self.residents = local;
            var changed = false;
            var next = self.namespace.services.first;
            while (next) |pool| : (next = pool.next) {
                const active = pool.active orelse continue;
                if (!placed(active, .{ .task = parent.value.id })) continue;
                self.residents = pool;
                const refused = if (pool == local and boundary == .checkpoint)
                    try Lifecycle.displace(self, a, .retire)
                else
                    try Lifecycle.retainActive(self, a);
                changed = changed or refused;
            }
            if (!changed) return;
            const refreshed = try self.task(a, parent.value.id);
            parent.deinit();
            parent.* = refreshed;
        }
        pub fn storedCut(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            work: ?state.Digest,
        ) !@import("../placement.zig").Cut {
            const p = @import("../placement.zig");
            if (work) |id| {
                var child = try self.workspaceWork(a, parent.id, id);
                defer child.deinit();
                const value = child.value;
                return .{
                    .execution = value.execution_revision,
                    .control = value.control_revision,
                    .realization = value.realization_revision,
                    .checkpoint = p.ObjectIdentity.from(value.checkpoint),
                    .outer = p.ObjectIdentity.optional(
                        if (value.outer_operation) |pending|
                            pending.capsule
                        else
                            value.runtime_capsule,
                    ),
                    .runtime = p.ObjectIdentity.optional(value.runtime),
                };
            }
            var saved = try rootOperation(self, a, parent);
            defer if (saved) |*item| item.deinit();
            return .{
                .execution = parent.execution_revision,
                .control = parent.revision,
                .realization = parent.realization_revision,
                .checkpoint = p.ObjectIdentity.from(parent.checkpoint),
                .outer = p.ObjectIdentity.optional(if (saved != null and
                    saved.?.value.pending != null) saved.?.value.pending.?.capsule else null),
                .runtime = p.ObjectIdentity.optional(parent.controller_runtime),
            };
        }
        pub fn placementFreeze(
            self: *Self,
            a: std.mem.Allocator,
            subject: @import("../placement.zig").Subject,
            peer_name: []const u8,
            expected: @import("../placement.zig").Cut,
            transfer: state.Digest,
        ) !@import("../placement.zig").Intent {
            // Separate controller and work subjects retain independent epochs.
            // This returns only after the source can no longer run the subject.
            const journal = @import("../placement_journal.zig");
            var parent = try self.task(a, subject.task);
            defer parent.deinit();
            try requireMovableControllerDependency(self, a, subject);
            const site = try placementSite(self);
            const peer = try placementPeer(self, peer_name);
            var prior = try journal.custody(store(self), a, subject);
            defer if (prior) |*saved| saved.deinit();
            if (prior == null and !try store(self).locallyAdmitted(subject.task))
                return error.CustodyNotLocal;
            const current =
                if (prior) |saved| saved.value else try initialCustody(self, a, subject, site);
            if (current.phase == .frozen and current.intent != null and
                std.meta.eql(current.intent.?.transfer, transfer))
            {
                const intent = current.intent.?;
                if (!std.meta.eql(intent.destination, peer.site) or
                    !std.meta.eql(intent.cut, expected))
                    return error.OperationConflict;
                return intent;
            }
            try current.requireLocal(site);
            try requireSettledPlacement(self, a, subject, site, transfer);
            try compatible(self, parent.value);
            if (!contracts.eql(expected, try currentCut(self, a, &parent, subject.work)))
                return error.StaleRevision;
            if (self.namespace.services.holdsPlacement(subject)) return error.UnsettledOccurrence;
            try @import("request_stage.zig").requireParked(a, store(self), subject.task);
            try requireSettledPlacementDelegations(self, a, parent.value, subject);
            try requireSettledPlacementOccurrences(self, a, subject);
            const intent = try placementFreezeIntent(
                self,
                a,
                subject,
                peer,
                site,
                current,
                expected,
                transfer,
            );
            try requireMoveIntent(self, a, intent, .freeze);
            const frozen = try current.freeze(site, intent);
            try retirePlacementSubject(self, a, subject);
            try publishPlacementFreeze(self, a, parent.value, subject, site, frozen, intent);
            if (subject.work == null)
                self.namespace.services.releaseFreezeWait(subject.task, transfer);
            var next = self.namespace.services.first;
            while (next) |pool| : (next = pool.next) pool.runnable.removePlacement(subject);
            return intent;
        }
        fn requireMoveIntent(
            self: *Self,
            a: std.mem.Allocator,
            intent: @import("../placement.zig").Intent,
            phase: enum { freeze, offer },
        ) !void {
            const journal = @import("../placement_journal.zig");
            var pending = try journal.pendingMove(store(self), a, intent.transfer) orelse return;
            defer pending.deinit();
            const move = pending.value;
            if (phase == .freeze and !contracts.eql(move.subject, intent.subject)) return;
            if (!move.matchesOrigin(intent)) return error.OperationConflict;
            const selected = try placementPeer(self, move.request.site.bytes);
            if (!contracts.eql(selected.site, intent.destination)) return error.OperationConflict;
        }
        fn retirePlacementSubject(
            self: *Self,
            a: std.mem.Allocator,
            subject: @import("../placement.zig").Subject,
        ) !void {
            // Retire before publication. If retirement fails, nothing has been
            // offered and the sole source retains its prior ownership.
            const selected: workspace.Subject = .{
                .task = subject.task,
                .work = subject.work,
            };
            const local = self.residents;
            defer self.residents = local;
            var next = self.namespace.services.first;
            while (next) |pool| : (next = pool.next) {
                self.residents = pool;
                if (pool.active) |active| if (placed(active, selected)) {
                    try Lifecycle.endActive(self, if (active.turn != null) .discard else .retire);
                };
                try Lifecycle.retireOwned(self, a, selected, placed);
            }
        }
        fn placed(active: Active, subject: workspace.Subject) bool {
            return contracts.eql(active.task, subject.task) and
                ((active.subject != .work and subject.work == null) or (active.subject == .work and
                    contracts.eql(@as(?state.Digest, active.subject.work), subject.work)));
        }
        pub fn requireSettledPlacement(
            self: *Self,
            a: std.mem.Allocator,
            subject: @import("../placement.zig").Subject,
            site: @import("../placement.zig").Site,
            transfer: ?state.Digest,
        ) !void {
            const p = @import("../placement.zig");
            const journal = @import("../placement_journal.zig");
            try journal.requireSettled(store(self), a, subject, site);
            if (subject.work != null) return;
            var moves = try store(self).database.prepare(
                "SELECT o.body FROM records r JOIN objects o ON o.digest=r.body " ++
                    "WHERE r.kind='placement_move' AND r.task=?",
                &.{.{ .blob = &subject.task }},
            );
            defer moves.deinit();
            while (try moves.step() == .row) {
                var moving = try contracts.decodeOwned(p.Move, a, try moves.bytes(0));
                defer moving.deinit();
                const move = moving.value;
                if (!contracts.eql(move.owner, site) or move.decision != null or
                    move.cancelled) continue;
                if (transfer) |id| if (contracts.eql(move.id, id)) continue;
                var prior = try journal.custody(store(self), a, move.subject) orelse
                    return error.UnsettledRemoteControl;
                defer prior.deinit();
                const signed = prior.value.decision orelse return error.UnsettledRemoteControl;
                if (!contracts.eql(move.id, signed.value.transfer) or
                    !contracts.eql(site, signed.value.source)) return error.UnsettledRemoteControl;
            }
        }
        fn requireSettledPlacementDelegations(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            subject: @import("../placement.zig").Subject,
        ) !void {
            if (subject.work) |work_id| {
                const ids = try workspaceIds(self, a, subject.task);
                defer a.free(ids);
                for (ids) |id| {
                    var child = try self.workspaceWork(a, subject.task, id);
                    defer child.deinit();
                    const ref = child.value.delegation orelse continue;
                    if (child.value.terminal() and child.value.answer_value == null) continue;
                    var delegation = try contracts.decodeOwned(
                        workspace.Delegation,
                        a,
                        try store(self).object(a, ref, null),
                    );
                    defer delegation.deinit();
                    if (!std.meta.eql(work_id, child.value.id) and
                        !std.meta.eql(work_id, delegation.value.work))
                        continue;
                    if (try delegationCurrent(self, a, parent, child.value))
                        return error.UnsettledOccurrence;
                }
            }
        }
        pub fn requireSettledPlacementOccurrences(
            self: *Self,
            a: std.mem.Allocator,
            subject: @import("../placement.zig").Subject,
        ) !void {
            var pending_rows = try store(self).database.prepare(
                "SELECT o.body FROM records r JOIN objects o ON o.digest=r.body W" ++
                    "HERE r.kind='occurrence' AND r.task=?",
                &.{.{ .blob = &subject.task }},
            );
            defer pending_rows.deinit();
            while (try pending_rows.step() == .row) {
                var pending =
                    try contracts.decodeOwned(occurrence.Occurrence, a, try pending_rows.bytes(0));
                defer pending.deinit();
                if (!std.meta.eql(pending.value.work, subject.work)) continue;
                if (pending.value.state == .dispatching or pending.value.state == .unknown)
                    return error.UnsettledOccurrence;
            }
        }
        fn placementFreezeIntent(
            self: *Self,
            a: std.mem.Allocator,
            subject: @import("../placement.zig").Subject,
            peer: @import("../placement.zig").Peer,
            site: @import("../placement.zig").Site,
            current: @import("../placement.zig").Custody,
            expected: @import("../placement.zig").Cut,
            transfer: state.Digest,
        ) !@import("../placement.zig").Intent {
            const p = @import("../placement.zig");
            const compatibility = try placementCompatibility(self, a, subject);
            const resources = try self.resourceIdentity(a);
            if (!std.meta.eql(compatibility, peer.compatibility) or
                !std.meta.eql(resources, peer.resource_binding)) return error.IncompatibleProfile;
            const intent: p.Intent = .{
                .transfer = transfer,
                .subject = subject,
                .source = site,
                .destination = peer.site,
                .source_native = self.profile.runtime_identity,
                .destination_native = peer.native_build,
                .epoch = current.epoch,
                .cut = expected,
                .compatibility = compatibility,
                .resources = resources,
                .disclosure = peer.disclosure_policy,
            };
            return intent;
        }
        fn publishPlacementFreeze(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            subject: @import("../placement.zig").Subject,
            site: @import("../placement.zig").Site,
            frozen: @import("../placement.zig").Custody,
            intent: @import("../placement.zig").Intent,
        ) !void {
            const journal = @import("../placement_journal.zig");
            var compiler_facts: Compiler.CompilerFacts = .{ .allocator = self.allocator };
            defer compiler_facts.deinit();
            const prior_compiler_facts = self.compiler_facts;
            if (self.compiler_facts == null) self.compiler_facts = &compiler_facts;
            defer self.compiler_facts = prior_compiler_facts;
            {
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const manifest = try store(self).archiveIndex(
                    arena.allocator(),
                    subject.task,
                    compilerReference(self.assets.manifest),
                );
                try prepareCompilerFacts(self, manifest, store(self));
            }
            try store(self).begin();
            defer store(self).rollback();
            const publication = if (self.certifier) |owner|
                try @import("../adaptive_transfer.zig").freeze(owner, intent)
            else
                null;
            try retainPlacementDirectory(self, a, subject, site);
            try journal.putCustody(store(self), a, frozen);
            try retainPlacementSnapshot(self, a, parent, subject, frozen, intent, publication);
            try self.namespace.commit("placement.freeze");
            if (subject.work == null and self.certifier != null)
                self.namespace.accounts.remove(self.namespace.allocator, subject.task);
        }
        fn retainPlacementDirectory(
            self: *Self,
            a: std.mem.Allocator,
            subject: @import("../placement.zig").Subject,
            site: @import("../placement.zig").Site,
        ) !void {
            const p = @import("../placement.zig");
            const journal = @import("../placement_journal.zig");
            // Enabling placement on an existing local task first records its
            // complete controller/work directory. Copies of its other subjects
            // cannot inherit implicit local custody at a destination.
            var controller =
                try journal.custody(store(self), a, .{ .task = subject.task });
            defer if (controller) |*record_value| record_value.deinit();
            if (controller) |saved| {
                if (subject.work == null) try settleCustodyMove(self, a, site, saved.value);
            } else {
                try journal.putCustody(
                    store(self),
                    a,
                    try initialCustody(self, a, .{ .task = subject.task }, site),
                );
            }
            const children = try workspaceIds(self, a, subject.task);
            defer a.free(children);
            for (children) |id| {
                var child =
                    try journal.custody(store(self), a, .{
                        .task = subject.task,
                        .work = id,
                    });
                defer if (child) |*record_value| record_value.deinit();
                if (child) |saved| {
                    if (subject.work == null or contracts.eql(id, subject.work.?))
                        try settleCustodyMove(self, a, site, saved.value);
                } else try journal.putCustody(
                    store(self),
                    a,
                    p.Custody.initial(.{ .task = subject.task, .work = id }, site),
                );
            }
        }
        fn retainPlacementSnapshot(
            self: *Self,
            a: std.mem.Allocator,
            parent: state.Task,
            subject: @import("../placement.zig").Subject,
            frozen: @import("../placement.zig").Custody,
            intent: @import("../placement.zig").Intent,
            publication: ?@import("../certification.zig").Job,
        ) !void {
            const p = @import("../placement.zig");
            // Capture the exact export while custody and its directory are still
            // unpublished. Later sibling progress cannot change this cut.
            var snapshot_arena = std.heap.ArenaAllocator.init(a);
            defer snapshot_arena.deinit();
            const snapshot_a = snapshot_arena.allocator();
            const manifest = try archive_api.prepare(
                snapshot_a,
                store(self),
                subject.task,
                self.assets.manifest,
                publication,
            );
            try validateArchiveAdmissions(self, snapshot_a, parent, manifest);
            const mark = self.rechecks.collect(intent.transfer);
            {
                errdefer self.rechecks.abandon(self.allocator, mark);
                try validateWorkspaceArchive(
                    self,
                    snapshot_a,
                    parent,
                    manifest.records.items,
                    .inspect,
                );
            }
            try self.rechecks.settle(self.allocator, mark);
            try archive_api.retainAssets(snapshot_a, store(self), self.assets.manifest);
            const snapshot: p.Snapshot = .{
                .id = frozen.id,
                .task = subject.task,
                .work = subject.work,
                .frozen = .{ .intent = intent, .manifest = manifest },
            };
            if (try store(self).recordBytes(
                snapshot_a,
                "placement_snapshot",
                snapshot.id,
                snapshot.task,
            )) |bytes| {
                snapshot_a.free(bytes);
                try store(self).putRecord(
                    p.Snapshot,
                    "placement_snapshot",
                    snapshot.id,
                    snapshot.task,
                    snapshot,
                );
            } else try store(self).createRecord(
                p.Snapshot,
                "placement_snapshot",
                snapshot.id,
                snapshot.task,
                snapshot,
            );
        }
        pub fn placementOffer(
            self: *Self,
            a: std.mem.Allocator,
            subject: @import("../placement.zig").Subject,
            peer_name: []const u8,
            path: []const u8,
        ) !@import("../placement.zig").Signed(@import("../placement.zig").Offer) {
            // Prepare the authenticated transport file locally. No peer sees an
            // offer until both its file and signed source record are durable.
            const journal = @import("../placement_journal.zig");
            var parent = try self.task(a, subject.task);
            defer parent.deinit();
            const peer = try placementPeer(self, peer_name);
            var saved = try journal.custody(store(self), a, subject) orelse
                return error.InvalidTransfer;
            defer saved.deinit();
            const site = try placementSite(self);
            if (saved.value.phase != .frozen or saved.value.intent == null or
                !std.meta.eql(saved.value.owner, site) or
                !std.meta.eql(saved.value.intent.?.source, site) or
                !std.meta.eql(saved.value.intent.?.destination, peer.site))
                return error.InvalidTransfer;
            try validatePlacementOfferProfile(self, a, saved.value.intent.?, peer);
            if (saved.value.offer) |prior| return replayPlacementOffer(
                self,
                a,
                subject,
                path,
                peer,
                prior,
            );
            try requireMoveIntent(self, a, saved.value.intent.?, .offer);
            return publishPlacementOffer(self, a, subject, path, peer, saved.value);
        }
        fn publishPlacementOffer(
            self: *Self,
            a: std.mem.Allocator,
            subject: @import("../placement.zig").Subject,
            path: []const u8,
            peer: @import("../placement.zig").Peer,
            custody: @import("../placement.zig").Custody,
        ) !@import("../placement.zig").Signed(@import("../placement.zig").Offer) {
            const p = @import("../placement.zig");
            const journal = @import("../placement_journal.zig");
            var snapshot =
                try record(self, p.Snapshot, a, "placement_snapshot", custody.id, subject.task);
            defer snapshot.deinit();
            const frozen_snapshot = snapshot.value.frozen orelse return error.InvalidTransfer;
            if (!std.meta.eql(frozen_snapshot.intent, custody.intent.?))
                return error.InvalidTransfer;
            const budget = try @import("../adaptive_transfer.zig").read(
                a,
                store(self),
                frozen_snapshot.intent.transfer,
            );
            const exported = try archive_api.writePrepared(
                self.allocator,
                self.io,
                store(self),
                frozen_snapshot.manifest,
                budget,
                self.assets.manifest,
                path,
                self.namespace,
            );
            var reader = try archive_api.Reader.open(a, path);
            defer reader.deinit();
            if (!std.meta.eql(reader.identity, exported.sha256) or reader.bytes != exported.bytes)
                return error.InvalidTransfer;
            try peer.admitArchive(reader.bytes);
            try reader.disclose(a, peer, subject);
            const signed = try p.sign(p.Offer, a, self.profile.placement.?.signing_key, .{
                .intent = custody.intent.?,
                .archive_digest = exported.sha256,
                .archive_bytes = exported.bytes,
            });
            const offered_value = try custody.offered(a, signed);
            try store(self).begin();
            defer store(self).rollback();
            try journal.putCustody(store(self), a, offered_value);
            try self.namespace.commit("placement.offer");
            return signed;
        }
        fn replayPlacementOffer(
            _: *Self,
            a: std.mem.Allocator,
            subject: @import("../placement.zig").Subject,
            path: []const u8,
            peer: @import("../placement.zig").Peer,
            prior: @import("../placement.zig").Signed(@import("../placement.zig").Offer),
        ) !@import("../placement.zig").Signed(@import("../placement.zig").Offer) {
            var retained = try archive_api.Reader.open(a, path);
            defer retained.deinit();
            if (!std.meta.eql(retained.identity, prior.value.archive_digest) or
                retained.bytes != prior.value.archive_bytes) return error.InvalidTransfer;
            try peer.admitArchive(retained.bytes);
            try retained.disclose(a, peer, subject);
            return prior;
        }
        fn validatePlacementOfferProfile(
            self: *Self,
            a: std.mem.Allocator,
            intent: @import("../placement.zig").Intent,
            peer: @import("../placement.zig").Peer,
        ) !void {
            if (!std.meta.eql(intent.source_native, self.profile.runtime_identity) or
                !std.meta.eql(intent.destination_native, peer.native_build) or
                !std.meta.eql(intent.compatibility, peer.compatibility) or
                !std.meta.eql(intent.resources, peer.resource_binding) or
                !contracts.eql(
                    intent.resources,
                    try self.resourceIdentity(a),
                ) or
                !std.meta.eql(intent.disclosure, peer.disclosure_policy))
                return error.IncompatibleProfile;
        }
        pub fn placementMove(
            self: *Self,
            a: std.mem.Allocator,
            subject: @import("../placement.zig").Subject,
            peer_name: []const u8,
            expected: @import("../placement.zig").Cut,
            transfer: state.Digest,
        ) !@import("../placement.zig").Signed(@import("../placement.zig").Decision) {
            // Native convenience operation over the same bilateral protocol. All
            // interruption paths retain frozen custody until a signed decision.
            const peer = try placementPeer(self, peer_name);
            if (peer.channel == null) return error.UnsupportedCapability;
            const directory = try placementDirectory(self, a);
            if (try self.placementStatus(a, subject)) |prior| if (prior.intent) |intent| {
                if (std.meta.eql(intent.transfer, transfer)) {
                    if (!std.meta.eql(intent.cut, expected) or !std.meta.eql(
                        intent.destination,
                        peer.site,
                    )) return error.OperationConflict;
                    if (prior.decision) |decision| {
                        try retirePlacementFiles(self, a, decision);
                        return decision;
                    }
                }
            };
            if (!try Transport.placementDispatchPermitted(self, a, subject, transfer, .move))
                return error.Unauthorized;
            _ = try placementFreeze(self, a, subject, peer_name, expected, transfer);
            const path = try std.fmt.allocPrint(a, "{s}/outgoing-{s}.par", .{
                directory,
                std.fmt.bytesToHex(transfer, .lower),
            });
            defer a.free(path);
            const offer = try placementOffer(self, a, subject, peer_name, path);
            const slot = try self.placement_peers.claim(self.allocator, peer.site);
            defer slot.release();
            const reused = slot.connected();
            var connection = try slot.open(self.allocator, self.io, peer, null);
            defer slot.finish();
            const prepared = try Transport.placementPreparedNotice(self, a);
            defer a.free(prepared.notice.value.fences.items);
            const noticed = connection.reconcilePrepared(
                a,
                prepared.notice,
                prepared.transfer,
                null,
            ) catch |err| blk: {
                if (!reused or err != error.PeerDisconnected) return err;
                connection = try slot.reopen(self.allocator, self.io, peer, null);
                break :blk try connection.reconcilePrepared(
                    a,
                    prepared.notice,
                    prepared.transfer,
                    null,
                );
            };
            defer a.free(noticed.value.fences.items);
            try Transport.placementNoticed(self, a, noticed);
            const decision = try connection.transfer(a, offer, path);
            try placementApplyDecision(self, a, subject, decision);
            return decision;
        }
        pub const OutboundMove = struct {
            action: state.Reference,
            withdraw_requested: bool,
        };
        pub fn outboundMove(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            signed: @import("../placement.zig").Signed(@import("../placement.zig").Decision),
        ) !?OutboundMove {
            const p = @import("../placement.zig");
            const id = signed.value.transfer;
            const bytes = try store(self).recordBytes(a, "placement_move", id, task) orelse
                return null;
            defer a.free(bytes);
            var saved = try contracts.decodeOwned(p.Move, a, bytes);
            defer saved.deinit();
            if (saved.value.cancelled) return null;
            try requireMove(saved.value, .{ .task = task }, signed);
            return .{
                .action = saved.value.action,
                .withdraw_requested = saved.value.withdraw_requested,
            };
        }
        pub fn requireMove(
            move: @import("../placement.zig").Move,
            subject: @import("../placement.zig").Subject,
            signed: @import("../placement.zig").Signed(@import("../placement.zig").Decision),
        ) !void {
            if (!contracts.eql(move.id, signed.value.transfer) or
                !contracts.eql(move.owner, signed.value.source) or
                !contracts.eql(move.subject, subject) or move.cancelled)
                return error.InvalidTransfer;
            if (move.decision) |prior| {
                if (!contracts.eql(prior, signed)) return error.OperationConflict;
            }
        }
        pub fn settleCustodyMove(
            self: *Self,
            a: std.mem.Allocator,
            site: @import("../placement.zig").Site,
            custody: @import("../placement.zig").Custody,
        ) !void {
            const signed = custody.decision orelse return;
            if (!contracts.eql(signed.value.source, site)) return;
            try completeMove(self, a, .{
                .task = custody.task,
                .work = custody.work,
            }, signed, .directory);
        }
        const Completion = union(enum) { joined, directory, returning: OutboundMove };
        pub fn completeMove(
            self: *Self,
            a: std.mem.Allocator,
            subject: @import("../placement.zig").Subject,
            signed: @import("../placement.zig").Signed(@import("../placement.zig").Decision),
            source: Completion,
        ) !void {
            const p = @import("../placement.zig");
            const id = signed.value.transfer;
            const bytes = try store(self).recordBytes(a, "placement_move", id, subject.task) orelse
                return if (source == .directory) {} else error.CorruptState;
            defer a.free(bytes);
            var saved = try contracts.decodeOwned(p.Move, a, bytes);
            defer saved.deinit();
            if (source == .directory and saved.value.cancelled) return;
            try requireMove(saved.value, subject, signed);
            if (source == .returning) {
                const prior = source.returning;
                if (!contracts.eql(prior.action, saved.value.action)) return error.InvalidArchive;
                saved.value.withdraw_requested = prior.withdraw_requested;
            } else if (saved.value.decision != null) return;
            saved.value.decision = signed;
            saved.value.last_error = null;
            saved.value.last_error_reason = null;
            try store(self).putRecord(p.Move, "placement_move", id, subject.task, saved.value);
        }
        pub fn placementApplyDecision(
            self: *Self,
            a: std.mem.Allocator,
            subject: @import("../placement.zig").Subject,
            signed: @import("../placement.zig").Signed(@import("../placement.zig").Decision),
        ) !void {
            const journal = @import("../placement_journal.zig");
            var parent = try self.task(a, subject.task);
            defer parent.deinit();
            var saved = try journal.custody(store(self), a, subject) orelse
                return error.InvalidTransfer;
            defer saved.deinit();
            const result = try saved.value.decided(a, signed);
            const joined = try Transport.joinMove(self, a, subject, signed.value.transfer);
            const changed = saved.value.decision == null;
            if (!changed and !joined) return retirePlacementFiles(self, a, signed);
            try store(self).begin();
            defer store(self).rollback();
            if (joined) try completeMove(self, a, subject, signed, .joined);
            if (changed) {
                if (self.certifier) |owner| try @import("../adaptive_transfer.zig").closeEscrow(
                    owner,
                    saved.value.intent.?,
                    if (signed.value.verdict == .refused) .restore else .surrender,
                );
                try journal.putCustody(store(self), a, result);
            }
            try self.namespace.commit("placement.decision");
            if (joined) Transport.releasePlacementJob(self);
            try retirePlacementFiles(self, a, signed);
            // Refusal releases custody but does not override a user's parked
            // state or implicitly select the next execution action.
        }
        pub fn placementRefuse(
            self: *Self,
            a: std.mem.Allocator,
            peer_name: []const u8,
            offered: @import("../placement.zig").Signed(@import("../placement.zig").Offer),
            reason: @import("../placement.zig").Refusal,
        ) !@import("../placement.zig").Signed(@import("../placement.zig").Decision) {
            const p = @import("../placement.zig");
            const journal = @import("../placement_journal.zig");
            try allowed(self);
            const peer = try placementPeer(self, peer_name);
            const site = try placementSite(self);
            try p.verify(p.Offer, a, offered, peer.site);
            if (!std.meta.eql(offered.value.intent.destination, site)) return error.InvalidTransfer;
            if (try journal.decision(store(self), a, offered.value.intent.transfer)) |existing| {
                var prior = existing;
                defer prior.deinit();
                try p.matchDecision(a, offered.value, prior.value);
                try retirePlacementFiles(self, a, prior.value);
                return prior.value;
            }
            const signed = try p.sign(
                p.Decision,
                a,
                self.profile.placement.?.signing_key,
                .{ .transfer = offered.value.intent.transfer, .offer_digest = try p.digest(
                    p.Offer,
                    a,
                    offered.value,
                ), .source = peer.site, .destination = site, .epoch = try std.math.add(
                    u64,
                    offered.value.intent.epoch,
                    1,
                ), .verdict = .{ .refused = reason } },
            );
            try store(self).begin();
            defer store(self).rollback();
            try journal.putDecision(store(self), a, site, offered.value, signed);
            try self.namespace.commit("placement.refused");
            try retirePlacementFiles(self, a, signed);
            return signed;
        }
    };
}
