const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const storage = @import("../store.zig");
const content = @import("protean_content");
const discovery = @import("../discovery.zig");
const json = @import("../json.zig");
const values = @import("../values.zig");
const archive_api = @import("../archive.zig");
const evaluator = @import("protean_evaluator");
const task_types = @import("types.zig");
const Admission = task_types.Admission;
const PlacementImport = task_types.PlacementImport;
const operation = task_types.operation;
const same = task_types.same;

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const acceptsMessages = Controller.acceptsMessages;
        const allowed = Lifecycle.allowed;
        const archiveAccess = Occurrences.archiveAccess;
        const compatible = Controller.compatible;
        const event = Records.event;
        const persist = Records.persist;
        const placementPeer = Transport.placementPeer;
        const placementSite = Lifecycle.placementSite;
        const prepareCompilerFacts = Compiler.prepareCompilerFacts;
        const receipt = Records.receipt;
        const record = Records.record;
        const recover = Recovery.recover;
        const recoverControllerResiduals = Recovery.recoverControllerResiduals;
        const replay = Records.replay;
        const retire = Lifecycle.retire;
        const retirePlacementFiles = Transport.retirePlacementFiles;
        const referenceRootDriver = Controller.referenceRootDriver;
        const rootOperation = Controller.rootOperation;
        const store = Lifecycle.store;
        const validateArchiveAdmissions = Occurrences.validateArchiveAdmissions;
        const validateResult = Root.validateResult;
        const validateRootOperation = Controller.validateRootOperation;
        const validateWorkspaceArchive = Snapshots.validateWorkspaceArchive;
        const workspaceIds = Recovery.workspaceIds;
        const Occurrences = @import("archive_occurrences.zig").Operations(Types, Self);
        const Compiler = @import("compiler_preparation.zig").Operations(Types, Self);
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const PlacementCustody = @import("placement_custody.zig").Operations(Types, Self);
        const requireSettled = PlacementCustody.requireSettledPlacementOccurrences;
        const Transport = @import("placement_transport.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Root = @import("root_execution.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Recovery = @import("work_recovery.zig").Operations(Types, Self);
        const Snapshots = @import("workspace_snapshots.zig").Operations(Types, Self);
        pub fn exportCheckpoint(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            path: []const u8,
        ) !archive_api.Exported {
            try archiveAccess(self, task_id);
            try self.namespace.barrier();
            var value = try self.task(a, task_id);
            defer value.deinit();
            try compatible(self, value.value);
            try PlacementCustody.retainController(self, a, &value, .checkpoint);
            var compiler_facts: Compiler.CompilerFacts = .{ .allocator = self.allocator };
            defer compiler_facts.deinit();
            const prior_compiler_facts = self.compiler_facts;
            if (self.compiler_facts == null) self.compiler_facts = &compiler_facts;
            defer self.compiler_facts = prior_compiler_facts;
            _ = try store(self).auditRetention(self.handlers, self.application.image_identity);
            {
                var arena = std.heap.ArenaAllocator.init(a);
                defer arena.deinit();
                const index = try store(self).archiveIndex(arena.allocator(), task_id, .{
                    .digest = storage.digest(self.assets.manifest),
                    .bytes = self.assets.manifest.len,
                });
                try validateArchiveAdmissions(self, arena.allocator(), value.value, index);
                try validateWorkspaceArchive(
                    self,
                    arena.allocator(),
                    value.value,
                    index.records.items,
                    .inspect,
                );
            }
            return archive_api.write(
                self.allocator,
                self.io,
                store(self),
                task_id,
                self.assets.manifest,
                path,
                self.namespace,
            );
        }
        pub fn importCheckpoint(
            self: *Self,
            a: std.mem.Allocator,
            id: []const u8,
            path: []const u8,
        ) !Admission {
            // A data-copy admission into a fresh namespace, not live custody.
            // Existing task IDs/receipts survive; current grants are never loaded
            // from the archive and no resident becomes runnable on import.
            return importCheckpointFrom(self, a, id, path, null);
        }
        pub fn placementAccept(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            peer_name: []const u8,
            offered: @import("../placement.zig").Signed(@import("../placement.zig").Offer),
            path: []const u8,
        ) !@import("../placement.zig").Signed(@import("../placement.zig").Decision) {
            const p = @import("../placement.zig");
            const journal = @import("../placement_journal.zig");
            try allowed(self);
            const peer = try placementPeer(self, peer_name);
            const site = try placementSite(self);
            const intent = offered.value.intent;
            try p.verify(p.Offer, a, offered, peer.site);
            if (!std.meta.eql(intent.destination, site)) return error.InvalidTransfer;
            if (try journal.decision(store(self), a, intent.transfer)) |existing| {
                var prior = existing;
                defer prior.deinit();
                try p.matchDecision(a, offered.value, prior.value);
                try retirePlacementFiles(self, a, prior.value);
                return prior.value;
            }
            if (!std.meta.eql(intent.destination_native, self.profile.runtime_identity) or
                !std.meta.eql(intent.source_native, peer.native_build) or
                !std.meta.eql(intent.compatibility, peer.compatibility) or
                !std.meta.eql(intent.resources, peer.resource_binding) or
                !std.meta.eql(
                    intent.resources,
                    try self.resourceIdentity(a),
                ) or
                !std.meta.eql(intent.disclosure, peer.disclosure_policy))
                return error.IncompatibleProfile;
            const signed = try p.sign(p.Decision, a, self.profile.placement.?.signing_key, .{
                .transfer = intent.transfer,
                .offer_digest = try p.digest(p.Offer, a, offered.value),
                .source = peer.site,
                .destination = site,
                .epoch = try std.math.add(u64, intent.epoch, 1),
                .verdict = .accepted,
            });
            _ = try importCheckpointFrom(self, a, operation_id, path, .{
                .offer = offered,
                .decision = signed,
                .peer = peer,
            });
            try retirePlacementFiles(self, a, signed);
            return signed;
        }
        fn importCheckpointFrom(
            self: *Self,
            a: std.mem.Allocator,
            id: []const u8,
            path: []const u8,
            placement: ?PlacementImport,
        ) !Admission {
            try archiveAccess(self, null);
            var reader = try archive_api.Reader.open(self.allocator, path);
            defer reader.deinit();
            const request = try importCheckpointRequest(self, a, &reader, placement);
            if (try replay(self, a, id, request)) |prior| return prior;
            var compiler_facts: Compiler.CompilerFacts = .{ .allocator = self.allocator };
            defer compiler_facts.deinit();
            const prior_compiler_facts = self.compiler_facts;
            if (self.compiler_facts == null) self.compiler_facts = &compiler_facts;
            defer self.compiler_facts = prior_compiler_facts;
            try prepareCompilerFacts(self, reader.manifest.value, &reader);
            try store(self).begin();
            defer store(self).rollback();
            const departure = try importNamespace(self, a, placement, &reader);
            defer if (departure) |prior| a.free(prior.executors);
            if (departure) |prior|
                try replaceDepartedTask(self, prior, reader.manifest.value.operations.items);
            try reader.acquire(store(self));
            var inspected = inspected: {
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const result = archive_api.inspect(
                    arena.allocator(),
                    store(self),
                    reader.manifest.value,
                    null,
                ) catch |err| return switch (err) {
                    error.MissingArtifact => error.InvalidArchive,
                    else => err,
                };
                break :inspected .{ .task = result.task, .current = result.current };
            };
            defer inspected.task.deinit();
            var value = inspected.task.value;
            const original_runtime = value.runtime_identity;
            try validateImportedProfile(self, &value);
            try validateImportedBuild(self, a, reader.manifest.value.build);
            const manifest = reader.manifest.value;
            try checkIncoming(self, a, value, original_runtime, manifest, placement);
            try validateImportedState(self, a, value, inspected.current);
            if (departure) |prior| try prior.complete(self, a);
            if (placement) |transfer| if (transfer.offer.value.intent.subject.work == null)
                try requireSettled(self, a, .{ .task = value.id });
            const accepted_custody =
                try acceptImportedCustody(self, a, value, original_runtime, placement);
            try retireImportedCustody(self, a, value.id, reader.manifest.value.records.items);
            if (departure) |prior| try restoreExecutors(self, a, prior.executors);
            try publishImportedCustody(self, a, &value, placement, accepted_custody);
            try restoreCertification(self, a, value.id, &reader, placement);
            return publishCheckpointImport(
                self,
                a,
                id,
                request,
                value,
                original_runtime,
                reader.identity,
                reader.manifest.value.build,
                placement,
            );
        }
        fn restoreCertification(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            reader: *const archive_api.Reader,
            placement: ?PlacementImport,
        ) !void {
            const owner = self.certifier orelse return error.InvalidState;
            try @import("request_stage.zig").importParked(
                a,
                store(self),
                task,
                reader.manifest.value.certification.stages.items,
            );
            try @import("../certification_archive.zig").admitTransfer(
                owner,
                task,
                reader.manifest.value.certification,
                reader.grant,
                placement != null,
            );
            try @import("../adaptive_transfer.zig").accepted(
                owner,
                task,
                if (placement) |p| p.offer.value.intent else null,
                reader.grant,
            );
        }
        fn checkIncoming(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            original_runtime: state.Digest,
            manifest: state.Archive,
            placement: ?PlacementImport,
        ) !void {
            const scope = if (placement) |incoming| incoming.offer.value.intent.transfer else null;
            const mark = self.rechecks.collect(scope);
            {
                errdefer self.rechecks.abandon(self.allocator, mark);
                try validateImportedArchive(self, a, value, original_runtime, manifest);
            }
            try self.rechecks.settle(self.allocator, mark);
        }
        fn validateImportedArchive(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            original_runtime: state.Digest,
            manifest: state.Archive,
        ) !void {
            // Restore only inside the unpublished transaction, then admit the
            // original operation identities and all related input history.
            try store(self).restoreArchiveIndex(a, manifest, value);
            try validateArchiveAdmissions(self, a, value, manifest);
            const owner = self.certifier orelse return error.InvalidState;
            var view: @import("../certification_archive.zig").ReplayFences = .{
                .owner = owner,
                .allocator = a,
                .recording = manifest.build,
                .hold = manifest.certification.hold,
                .carried = manifest.certification.fences.items,
            };
            defer view.deinit();
            self.carried_fences = &view;
            defer self.carried_fences = null;
            var recording = value;
            recording.runtime_identity = original_runtime;
            try validateWorkspaceArchive(self, a, recording, manifest.records.items, .retain);
            // This transaction contains untrusted, unpublished archive data.
            // Reuse the closure validator without treating semantic rejection
            // as corruption of the committed namespace. Store integrity and
            // rollback failures retain their own fencing behavior.
            _ = try @import("../retention.zig").verify(store(self), self.handlers);
        }
        const Departure = struct {
            revision: u64,
            task: state.TaskId,
            decision: @import("../placement.zig").Signed(@import("../placement.zig").Decision),
            move: ?PlacementCustody.OutboundMove,
            executors: []@import("../placement.zig").Succession,

            fn complete(prior: Departure, self: *Self, a: std.mem.Allocator) !void {
                const move = prior.move orelse return;
                const subject: @import("../placement.zig").Subject = .{ .task = prior.task };
                try PlacementCustody.completeMove(self, a, subject, prior.decision, .{
                    .returning = move,
                });
            }
        };
        fn importNamespace(
            self: *Self,
            a: std.mem.Allocator,
            placement: ?PlacementImport,
            reader: *archive_api.Reader,
        ) !?Departure {
            const db = store(self);
            try db.writing();
            const busy = self.residents.occupied() or self.runnable.len != 0;
            if (placement == null and (busy or db.head.generation != 0))
                return error.NonEmptyNamespace;
            var rows = try db.database.prepare("SELECT id FROM tasks LIMIT 2", &.{});
            defer rows.deinit();
            if (try rows.step() == .done) {
                if (busy) return error.NonEmptyNamespace;
                return null;
            }
            const transfer = placement orelse return error.NonEmptyNamespace;
            const intent = transfer.offer.value.intent;
            if (intent.subject.work != null or !same(try rows.bytes(0), &intent.subject.task) or
                try rows.step() == .row) return error.NonEmptyNamespace;
            var local = try db.decodedTask(a, intent.subject.task);
            defer local.deinit();
            const manifest = reader.manifest.value;
            const body = try reader.object(a, manifest.task, null);
            defer a.free(body);
            var incoming = try contracts.decodeBorrowed(state.Task, a, body);
            defer incoming.deinit();
            if (!contracts.eql(local.value.id, incoming.value.id) or
                !same(local.value.principal.bytes, incoming.value.principal.bytes) or
                !same(local.value.tenant.bytes, incoming.value.tenant.bytes))
                return error.NonEmptyNamespace;
            const journal = @import("../placement_journal.zig");
            var custody = try journal.custody(db, a, intent.subject) orelse
                return error.NonEmptyNamespace;
            defer custody.deinit();
            const home = try placementSite(self);
            const current = custody.value;
            if (current.phase != .away or current.epoch <= local.value.controller_epoch or
                intent.epoch < current.epoch) return error.NonEmptyNamespace;
            const lineage = try journal.controllerLineage(db, a, intent.subject.task);
            defer a.free(lineage);
            var start: usize = 0;
            while (start < lineage.len and lineage[start].epoch() <= local.value.controller_epoch)
                start += 1;
            const known = lineage[start..];
            if (known.len != current.epoch - local.value.controller_epoch or known[0] != .move)
                return error.NonEmptyNamespace;
            const departed = known[0].move.decision;
            if (departed.value.verdict != .accepted or
                departed.value.epoch != local.value.controller_epoch + 1 or
                !contracts.eql(departed.value.source, home) or
                known[0].move.offer.value.intent.epoch != local.value.controller_epoch)
                return error.NonEmptyNamespace;
            var saved = try journal.decision(db, a, departed.value.transfer) orelse
                return error.NonEmptyNamespace;
            defer saved.deinit();
            if (!contracts.eql(saved.value, departed)) return error.NonEmptyNamespace;
            const executors = try departedExecutors(self, a, intent.subject.task, home);
            errdefer a.free(executors);
            if (busy or !try continuesDeparture(a, reader, known, current, intent))
                return error.NonEmptyNamespace;
            return .{
                .task = intent.subject.task,
                .decision = departed,
                .revision = known[0].move.offer.value.intent.cut.control,
                .executors = executors,
                .move = try PlacementCustody.outboundMove(self, a, intent.subject.task, departed),
            };
        }
        fn departedExecutors(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            home: @import("../placement.zig").Site,
        ) ![]@import("../placement.zig").Succession {
            var executors: std.ArrayList(@import("../placement.zig").Succession) = .empty;
            defer executors.deinit(a);
            const journal = @import("../placement_journal.zig");
            const db = store(self);
            const children = try workspaceIds(self, a, task);
            defer a.free(children);
            for (children) |work| {
                var child = try journal.custody(db, a, .{ .task = task, .work = work });
                defer if (child) |*c| c.deinit();
                const held = if (child) |c|
                    c.value.phase != .away and contracts.eql(c.value.owner, home)
                else
                    try db.locallyAdmitted(task);
                if (held) return error.ChildCustodyRetained;
                const saved = child orelse continue;
                const proof = try saved.value.succession() orelse continue;
                if (contracts.eql(proof.decision.value.source, home))
                    try executors.append(a, proof);
            }
            return executors.toOwnedSlice(a);
        }
        fn restoreExecutors(
            self: *Self,
            a: std.mem.Allocator,
            executors: []const @import("../placement.zig").Succession,
        ) !void {
            const p = @import("../placement.zig");
            const journal = @import("../placement_journal.zig");
            const Control = @import("placement_control.zig").Operations(Types, Self);
            for (executors) |proof| {
                const intent = proof.offer.value.intent;
                var copied = try journal.custody(store(self), a, intent.subject) orelse continue;
                defer copied.deinit();
                const prior = copied.value;
                if (!contracts.eql(prior.owner, intent.source)) continue;
                const head: p.Executor = .{ .site = prior.owner, .epoch = prior.epoch };
                _ = try p.routeNext(a, intent.subject, head, proof);
                try Control.followMove(self, a, prior, proof.offer, proof.decision);
            }
        }
        fn continuesDeparture(
            a: std.mem.Allocator,
            reader: *archive_api.Reader,
            known: []const @import("../placement.zig").ControllerTransition,
            directory: @import("../placement.zig").Custody,
            intent: @import("../placement.zig").Intent,
        ) !bool {
            const p = @import("../placement.zig");
            const Edge = struct { source: p.Site, destination: p.Site };
            var path: std.AutoHashMapUnmanaged(u64, Edge) = .empty;
            defer path.deinit(a);
            const first = known[0].epoch();
            var last_move = known[0].move;
            for (known) |proof| if (proof == .move) {
                last_move = proof.move;
            };
            if (!contracts.eql(last_move.decision, directory.decision orelse return false) or
                !contracts.eql(last_move.offer, directory.offer orelse return false) or
                !contracts.eql(last_move.decision.value.destination, directory.owner)) return false;
            for (reader.manifest.value.records.items) |row| {
                if (row.kind != .placement_succession and row.kind != .placement_behavior) continue;
                const raw = try reader.object(a, row.body, null);
                defer a.free(raw);
                const proof: p.ControllerTransition = switch (row.kind) {
                    .placement_succession => blk: {
                        var move = try contracts.decodeBorrowed(p.Succession, a, raw);
                        defer move.deinit();
                        if (!contracts.eql(intent.subject, move.value.offer.value.intent.subject))
                            continue;
                        break :blk .{ .move = move.value };
                    },
                    .placement_behavior => blk: {
                        var change = try contracts.decodeBorrowed(p.BehaviorRecord, a, raw);
                        defer change.deinit();
                        break :blk .{ .behavior = change.value.decision };
                    },
                    else => unreachable,
                };
                const epoch = proof.epoch();
                if (epoch < first) continue;
                if (epoch > intent.epoch) return false;
                if (epoch <= directory.epoch and
                    !contracts.eql(known[@intCast(epoch - first)], proof)) return false;
                const entry = try path.getOrPut(a, epoch);
                if (entry.found_existing) return false;
                entry.value_ptr.* = switch (proof) {
                    .move => |move| .{
                        .source = move.decision.value.source,
                        .destination = move.decision.value.destination,
                    },
                    .behavior => |change| .{
                        .source = change.value.owner,
                        .destination = change.value.owner,
                    },
                };
            }
            if (path.count() != intent.epoch - known[0].move.offer.value.intent.epoch) return false;
            var current = known[0].move.decision.value.source;
            var epoch = known[0].move.offer.value.intent.epoch;
            while (epoch < intent.epoch) {
                epoch += 1;
                const edge = path.get(epoch) orelse return false;
                if (!contracts.eql(edge.source, current)) return false;
                current = edge.destination;
            }
            return contracts.eql(current, intent.source);
        }
        fn retainDepartedReceipts(
            self: *Self,
            prior: Departure,
            incoming: []const state.ArchiveOperation,
        ) !void {
            const db = store(self);
            var shared: std.StringHashMapUnmanaged(state.Digest) = .empty;
            defer shared.deinit(self.allocator);
            for (incoming) |row| {
                const key = row.key.bytes;
                const entry = try shared.getOrPut(self.allocator, key);
                if (entry.found_existing) return error.InvalidArchive;
                entry.value_ptr.* = row.body.digest;
            }
            try db.installReturnedReceipts();
            var returned = try db.database.prepare(
                "SELECT id,receipt FROM returned_receipts",
                &.{},
            );
            defer returned.deinit();
            while (try returned.step() == .row) {
                const digest = shared.get(try returned.bytes(0)) orelse continue;
                if (!same(&digest, try returned.bytes(1))) return error.OperationConflict;
            }
            var query = try db.database.prepare(
                "SELECT id,receipt FROM operations WHERE task=?",
                &.{.{ .blob = &prior.task }},
            );
            defer query.deinit();
            while (try query.step() == .row) {
                const key = try query.bytes(0);
                if (shared.get(key)) |digest| {
                    if (!same(&digest, try query.bytes(1))) return error.OperationConflict;
                    continue;
                }
                try retainWorkReply(self, prior, key);
            }
        }

        fn retainWorkReply(self: *Self, prior: Departure, key: []const u8) !void {
            const Commands = @import("workspace_commands.zig").Operations(Types, Self);
            const db = store(self);
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const bytes = try db.savedReceipt(a, key) orelse return error.CorruptState;
            const decoded = try contracts.decodeOwned(state.Receipt, a, bytes);
            const saved = decoded.value;
            if (saved.revision <= prior.revision or saved.method != .workspace or
                saved.workspace_kind != .work) return error.InvalidArchive;
            const observation = try Commands.workspaceAdmissionObservation(self, a, prior.task, .{
                .receipt = saved,
                .replayed = true,
            }, .departure);
            const reply = try db.putObject(try json.canonical(a, observation));
            try db.database.run(
                "INSERT INTO returned_receipts SELECT id,request,receipt,task,? " ++
                    "FROM operations WHERE id=?",
                &.{ .{ .blob = &reply.digest }, .{ .text = key } },
            );
        }

        fn replaceDepartedTask(
            self: *Self,
            prior: Departure,
            incoming: []const state.ArchiveOperation,
        ) !void {
            const task = prior.task;
            const db = store(self);
            try retainDepartedReceipts(self, prior, incoming);
            const cert = @import("../certification.zig");
            try db.writing();
            try db.request_holds.retireTask(db.allocator, task);
            db.invalidateArchiveIndex();
            try db.database.run(
                "DELETE FROM unsealed_dispatches WHERE attempt IN " ++
                    "(SELECT id FROM records WHERE task=? AND kind='attempt')",
                &.{.{ .blob = &task }},
            );
            inline for (.{ "records", "events", "operations", "temp.rejected_attempts" }) |table|
                try db.database.run("DELETE FROM " ++ table ++ " WHERE task=?", &.{.{
                    .blob = &task,
                }});
            try db.database.run("DELETE FROM tasks WHERE id=?", &.{.{ .blob = &task }});
            std.debug.assert(try db.database.changes() == 1);
            try db.database.exec(
                \\WITH RECURSIVE retained(digest) AS (
                \\ SELECT receipt FROM returned_receipts UNION
                \\ SELECT d.child FROM dependencies d JOIN retained r ON d.parent=r.digest
                \\) DELETE FROM dependencies WHERE parent NOT IN (SELECT digest FROM retained)
            );
            try db.database.run(
                "DELETE FROM objects WHERE digest NOT IN (" ++
                    "SELECT receipt FROM returned_receipts UNION " ++
                    "SELECT observation FROM returned_receipts UNION " ++
                    "SELECT child FROM dependencies UNION " ++
                    "SELECT substr(body,?,32) FROM certification WHERE kind=? UNION " ++
                    "SELECT substr(body,?,32) FROM certification WHERE kind=?)",
                &.{
                    .{ .integer = @offsetOf(cert.Origin, "image") + 1 },
                    .{ .integer = @backingInt(cert.Kind.origin) },
                    .{ .integer = @offsetOf(cert.Origin, "runtime") + 1 },
                    .{ .integer = @backingInt(cert.Kind.origin) },
                },
            );
            const scoped = [_]cert.Kind{
                .exposure,
                .suspect,
                .policy,
                .request_stage,
                .request_outer,
                .ledger,
                .adaptive_selection,
                .adaptive_arrival,
                .adaptive_stream,
                .adaptive_authority,
                .unpaired,
                .exposure_window,
            };
            for (scoped) |kind| {
                try db.database.run(
                    "DELETE FROM certification WHERE kind=? AND substr(id,1,16)=?",
                    &.{ .{ .integer = @backingInt(kind) }, .{ .blob = &task } },
                );
            }
        }
        fn importCheckpointRequest(
            _: *Self,
            a: std.mem.Allocator,
            reader: *archive_api.Reader,
            placement: ?PlacementImport,
        ) !state.Digest {
            return if (placement) |transfer| blk: {
                if (!std.meta.eql(reader.identity, transfer.offer.value.archive_digest) or
                    reader.bytes != transfer.offer.value.archive_bytes)
                    return error.InvalidTransfer;
                try transfer.peer.admitArchive(reader.bytes);
                try reader.disclose(a, transfer.peer, transfer.offer.value.intent.subject);
                const Request = struct {
                    method: state.Method,
                    archive: state.Digest,
                    transfer: state.Digest,
                };
                break :blk try operation(Request, a, .{
                    .method = .import_checkpoint,
                    .archive = reader.identity,
                    .transfer = transfer.offer.value.intent.transfer,
                });
            } else blk: {
                const Request = struct { method: state.Method, archive: state.Digest };
                break :blk try operation(Request, a, .{
                    .method = .import_checkpoint,
                    .archive = reader.identity,
                });
            };
        }
        fn validateImportedProfile(self: *Self, value: *state.Task) !void {
            if (!same(value.*.principal.bytes, self.profile.authority.principal) or
                !same(value.*.tenant.bytes, self.profile.authority.tenant)) return error.Denied;
            value.*.runtime_identity = self.profile.runtime_identity;
            value.*.schedule = .parked;
            try compatible(self, value.*);
            if (!same(value.*.input_schema_id.bytes, Types.input_schema_id) or
                !same(value.*.output_schema_id.bytes, Types.output_schema_id) or
                !same(value.*.failure_schema_id.bytes, Types.failure_schema_id) or
                !same(value.*.message_schema_id.bytes, Types.message_schema_id))
                return error.IncompatibleProfile;
        }
        fn validateImportedBuild(
            self: *Self,
            a: std.mem.Allocator,
            reference: state.Reference,
        ) !void {
            const build_bytes = try store(self).object(a, reference, null);
            defer a.free(build_bytes);
            var build = try json.parseAsset(a, build_bytes, build_bytes.len);
            defer build.deinit();
            for ([_][]const u8{
                "native_host_contract",
                "protocol",
                "client_mapping",
                "state_format",
                "program_sha256",
                "program_identity",
                "application_assets_sha256",
                "optimize",
            }) |field| {
                const expected =
                    json.get(self.application.manifest, field) orelse return error.InvalidAssets;
                try discovery.sameField(build.value, field, try json.text(expected));
            }
            const dependencies =
                json.get(build.value, "dependencies") orelse return error.InvalidArchive;
            const current_dependencies = json.get(self.application.manifest, "dependencies") orelse
                return error.InvalidAssets;
            for ([_][]const u8{ "world", "boundary" }) |field| try discovery.sameField(
                dependencies,
                field,
                try json.text(json.get(current_dependencies, field) orelse
                    return error.InvalidAssets),
            );
            const compiler = json.get(build.value, "compiler") orelse return error.InvalidArchive;
            const current_compiler =
                json.get(self.application.manifest, "compiler") orelse return error.InvalidAssets;
            try discovery.sameField(
                compiler,
                "version",
                try json.text(json.get(current_compiler, "version") orelse
                    return error.InvalidAssets),
            );
        }
        fn acceptImportedCustody(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            original_runtime: state.Digest,
            placement: ?PlacementImport,
        ) !?@import("../placement.zig").Custody {
            return if (placement) |transfer| accepted: {
                const p = @import("../placement.zig");
                const intent = transfer.offer.value.intent;
                if (!std.meta.eql(value.id, intent.subject.task) or
                    !std.meta.eql(original_runtime, intent.source_native) or
                    !contracts.eql(
                        try PlacementCustody.storedCut(self, a, value, intent.subject.work),
                        intent.cut,
                    ) or
                    !std.meta.eql(
                        try self.placementCompatibility(a, intent.subject),
                        intent.compatibility,
                    )) return error.InvalidTransfer;
                var frozen = try @import("../placement_journal.zig").custody(
                    store(self),
                    a,
                    intent.subject,
                ) orelse return error.InvalidTransfer;
                defer frozen.deinit();
                break :accepted try p.accept(
                    a,
                    try placementSite(self),
                    frozen.value,
                    transfer.offer,
                    transfer.decision,
                );
            } else null;
        }
        fn retireImportedCustody(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            records: []const state.ArchiveRecord,
        ) !void {
            for (records) |row| if (row.kind == .placement_custody) {
                var copied = try record(
                    self,
                    @import("../placement.zig").Custody,
                    a,
                    "placement_custody",
                    row.id,
                    task_id,
                );
                defer copied.deinit();
                if (copied.value.phase != .away) {
                    copied.value.phase = .away;
                    try @import("../placement_journal.zig").putCustody(
                        store(self),
                        a,
                        copied.value,
                    );
                }
            };
        }
        fn publishImportedCustody(
            self: *Self,
            a: std.mem.Allocator,
            value: *state.Task,
            placement: ?PlacementImport,
            accepted_custody: ?@import("../placement.zig").Custody,
        ) !void {
            if (placement) |transfer| {
                const p = @import("../placement.zig");
                const journal = @import("../placement_journal.zig");
                const intent = transfer.offer.value.intent;
                // Copied controller/work data grants no custody over another
                // subject. Legacy unregistered subjects stay at the source.
                const others = try workspaceIds(self, a, value.*.id);
                defer a.free(others);
                for (others) |work_id| if (!std.meta.eql(
                    intent.subject.work,
                    @as(?state.Digest, work_id),
                )) {
                    var prior = try journal.custody(store(self), a, .{
                        .task = value.*.id,
                        .work = work_id,
                    });
                    defer if (prior) |*record_value| record_value.deinit();
                    if (prior == null) try journal.putCustody(
                        store(self),
                        a,
                        p.Custody.initial(.{ .task = value.*.id, .work = work_id }, intent.source),
                    );
                };
                if (intent.subject.work != null) {
                    var prior =
                        try journal.custody(store(self), a, .{ .task = value.*.id });
                    defer if (prior) |*record_value| record_value.deinit();
                    if (prior == null) {
                        var controller = p.Custody.initial(.{ .task = value.*.id }, intent.source);
                        controller.epoch = value.*.controller_epoch;
                        try journal.putCustody(store(self), a, controller);
                    }
                }
                try retire(self, a);
                try journal.putCustody(store(self), a, accepted_custody.?);
                if (intent.subject.work == null) {
                    if (value.*.controller_succession != null or
                        value.*.controller_epoch != intent.epoch)
                        return error.InvalidTransfer;
                    value.*.controller_epoch = accepted_custody.?.epoch;
                }
                try journal.putDecision(
                    store(self),
                    a,
                    try placementSite(self),
                    transfer.offer.value,
                    transfer.decision,
                );
            }
        }
        fn publishCheckpointImport(
            self: *Self,
            a: std.mem.Allocator,
            id: []const u8,
            request: state.Digest,
            imported: state.Task,
            original_runtime: state.Digest,
            archive_identity: state.Digest,
            build_reference: state.Reference,
            placement: ?PlacementImport,
        ) !Admission {
            var value = imported;
            const previous = value.revision;
            value.revision = try std.math.add(u64, previous, 1);
            const origin: state.Origin = .{
                .id = archive_identity,
                .task = value.id,
                .build = build_reference,
                .native_identity = original_runtime,
                .source_revision = previous,
                .transfer = if (placement) |transfer|
                    transfer.offer.value.intent.transfer
                else
                    null,
            };
            try store(self).createRecord(state.Origin, "origin", origin.id, value.id, origin);
            var event_data = json.object();
            try json.put(
                a,
                &event_data,
                "archive_sha256",
                json.string(try a.dupe(u8, &std.fmt.bytesToHex(archive_identity, .lower))),
            );
            try event(self, &value, .imported, try json.canonical(a, event_data));
            const admitted =
                try receipt(self, a, .import_checkpoint, id, request, value, .imported, null, null);
            try persist(self, a, value, previous, "checkpoint.import", .preserve);
            // Imported pending lookups have no live worker in this owner.
            // A crash before this ordinary transition is handled on reopen.
            if (placement == null or placement.?.offer.value.intent.subject.work != null) {
                try recover(self, a, value.id);
                try recoverControllerResiduals(self, a, value.id);
            }
            return admitted;
        }
        fn validatePendingMessages(self: *Self, a: std.mem.Allocator, value: state.Task) !void {
            // Ordering and byte bounds belong to the pending projection. Complete
            // typed payload/receipt/occurrence coherence is checked for all history
            // by validateArchiveAdmissions and validateOccurrenceProvenance.
            if (value.messages.items.len != 0 and (value.terminal() or !acceptsMessages(self)))
                return error.InvalidArchive;
            var previous: u64 = 0;
            for (value.messages.items, 0..) |id, index| {
                var decoded = try record(self, state.Message, a, "message", id, value.id);
                defer decoded.deinit();
                const item = decoded.value;
                if (item.ordinal <= previous) return error.InvalidArchive;
                previous = item.ordinal;
                if (item.disposition == .acquired and index != 0) return error.InvalidArchive;
            }
        }
        pub fn validateCancellation(
            a: std.mem.Allocator,
            value: anytype,
            outcome: data.invocation.Outcome,
            checkpoint: []const u8,
        ) !void {
            // Bind native intent to the actual kernel cancellation, for roots and
            // children alike. A repeated cancel preserves any existing reason and
            // therefore cannot establish this agreement.
            if (value.cancellation_applied and value.cancellation == null)
                return error.InvalidArchive;
            var graph: ?data.state_image.Owned = null;
            defer if (graph) |*decoded| decoded.deinit();
            const actual: ?data.invocation.Reason = switch (outcome) {
                .cancelled => |cancelled| cancelled.reason,
                .failed => |failure| failure.cancellation,
                .completed => null,
                else => blk: {
                    graph = try data.state_image.decodeGraph(a, checkpoint);
                    var found: ?data.invocation.Reason = null;
                    for (graph.?.state.nodes) |item| {
                        if (item.record != .exit) continue;
                        const reason = item.record.exit.cancellation orelse continue;
                        if (reason != .text) return error.InvalidArchive;
                        if (found) |prior| if (!same(prior.text, reason.text))
                            return error.InvalidArchive;
                        found = reason;
                    }
                    break :blk found;
                },
            };
            if (value.cancellation_applied != (actual != null)) return error.InvalidArchive;
            if (actual) |reason| {
                const intent = value.cancellation orelse return error.InvalidArchive;
                if (reason != .text or !same(reason.text, intent.bytes))
                    return error.InvalidArchive;
            }
        }
        fn validateImportedState(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            pending: ?occurrence.Occurrence,
        ) !void {
            if (value.cancellation_applied and value.cancellation == null)
                return error.InvalidArchive;
            try validatePendingMessages(self, a, value);
            var saved_operation = try rootOperation(self, a, value);
            defer if (saved_operation) |*saved| saved.deinit();
            if (saved_operation) |saved| _ =
                try validateRootOperation(self, a, value, saved.value);
            var decoded = try observeImportedState(self, a, value);
            defer decoded.deinit();
            try validateImportedOutcome(self, a, value, pending, decoded.value);
        }
        fn observeImportedState(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
        ) !data.invocation.Owned(data.invocation.Outcome) {
            const driver = restored: {
                // Restore owns its admitted input. Release the serialized copy
                // before reconstruction, even when the caller uses an arena.
                const guest_checkpoint =
                    try store(self).object(self.allocator, value.checkpoint, null);
                defer self.allocator.free(guest_checkpoint);
                break :restored try referenceRootDriver(
                    self,
                    a,
                    value,
                    .{ .state = guest_checkpoint },
                );
            };
            defer evaluator.endOrReap(driver, .discard, self.roots.reaper()) catch
                self.namespace.fence();
            try probeImportValidation(self, driver);
            const publication = try driver.drive(a, .none, 0);
            const observed = publication.outcome;
            defer a.free(observed);
            const prior = try store(self).object(a, value.outcome, null);
            defer a.free(prior);
            if (!same(observed, prior)) return error.InvalidArchive;
            const checkpoint = publication.checkpoint;
            if (!same(&storage.digest(checkpoint), &value.checkpoint.digest) or
                checkpoint.len != value.checkpoint.bytes) return error.InvalidArchive;
            var decoded = try data.invocation.decode(data.invocation.Outcome, a, observed);
            errdefer decoded.deinit();
            if (!same(@tagName(decoded.value), @tagName(value.outcome_kind)))
                return error.InvalidArchive;
            try validateCancellation(a, value, decoded.value, checkpoint);
            try probeImportValidation(self, driver);
            return decoded;
        }
        fn probeImportValidation(self: *Self, driver: *evaluator.Driver) !void {
            if (comptime @import("builtin").is_test)
                if (self.import_validation_probe) |probe| try probe(driver);
        }
        fn validateImportedOutcome(
            self: *Self,
            a: std.mem.Allocator,
            value: state.Task,
            pending: ?occurrence.Occurrence,
            outcome: data.invocation.Outcome,
        ) !void {
            switch (outcome) {
                .requested => |requested| {
                    const current = pending orelse return error.InvalidArchive;
                    var request =
                        try data.invocation.decode(data.invocation.Request, a, requested.request);
                    defer request.deinit();
                    if (!same(&current.request, &request.value.request_identity))
                        return error.InvalidArchive;
                    if (requested.request.len != current.request_object.bytes or !same(
                        &storage.digest(requested.request),
                        &current.request_object.digest,
                    )) return error.InvalidArchive;
                },
                .completed => |bytes| {
                    if (value.result == null or !same(
                        &value.result.?.digest,
                        &storage.digest(bytes),
                    )) return error.InvalidArchive;
                    try validateImportedResult(self, Types.Output, a, value, bytes);
                },
                .failed => |failure| {
                    if (value.result == null or !same(
                        &value.result.?.digest,
                        &value.outcome.digest,
                    )) return error.InvalidArchive;
                    try validateImportedResult(self, Types.Failure, a, value, failure.value);
                },
                .cancelled => {
                    if (value.result == null or
                        !same(&value.result.?.digest, &value.outcome.digest) or
                        value.client_result != null or
                        value.result_artifact != null)
                        return error.InvalidArchive;
                },
                else => {},
            }
            if (!value.terminal() and (value.result != null or value.client_result != null or
                value.result_artifact != null))
                return error.InvalidArchive;
        }
        fn validateImportedResult(
            self: *Self,
            comptime T: type,
            a: std.mem.Allocator,
            value: state.Task,
            bytes: []const u8,
        ) !void {
            var decoded = try contracts.decodeOwned(T, a, bytes);
            defer decoded.deinit();
            try validateResult(self, T, a, value, decoded.value);
            var hasher = content.Sha256.init(.{});
            const rendered_bytes = try json.canonicalDigest(
                self.allocator,
                try values.toJson(T, a, decoded.value),
                try store(self).database.blobLimit(),
                &hasher,
            );
            const reference = value.client_result orelse return error.InvalidArchive;
            if (reference.bytes != rendered_bytes or
                !same(&reference.digest, &hasher.finalResult())) return error.InvalidArchive;
            // Verify all stored bytes without retaining a second large value.
            try store(self).objectRange(reference, 0, &.{});
            if (value.result_artifact) |id| {
                var artifact =
                    try record(self, state.Artifact, a, "artifact", id, value.id);
                defer artifact.deinit();
                if (!same(&artifact.value.value.digest, &reference.digest) or
                    artifact.value.value.bytes != reference.bytes) return error.InvalidArchive;
                const schema_id = artifact.value.schema_id orelse return error.InvalidArchive;
                if (!same(artifact.value.media_type.bytes, "application/json") or !same(
                    schema_id.bytes,
                    if (value.outcome_kind ==
                        .completed) value.output_schema_id.bytes else value.failure_schema_id.bytes,
                )) return error.InvalidArchive;
            } else if (rendered_bytes > (@import("../protocol.zig").Limits{}).inline_bytes)
                return error.InvalidArchive;
        }
    };
}
