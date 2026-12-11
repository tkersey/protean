const std = @import("std");
const contracts = @import("protean_contracts");
const data = @import("horos_data");
const state = @import("../state.zig");
const occurrence = @import("../occurrence.zig");
const storage = @import("../store.zig");
const kosmos = @import("kosmos");
const json = @import("../json.zig");
const values = @import("../values.zig");
const workspace = @import("../workspace_state.zig");
const build_job = @import("../workspace_build.zig");
const instrument = @import("../workspace_instrument.zig");
const wp = @import("../workspace_projection.zig");
const wc = contracts.workspace;
const construction = @import("../program_construction.zig");
const task_types = @import("types.zig");
const Admission = task_types.Admission;
const CompilerFact = task_types.CompilerFact;
const SelectedRuntime = task_types.SelectedRuntime;
const Work = task_types.Work;
const name = task_types.name;
const operation = task_types.operation;
const same = task_types.same;
const releaseRuntime = task_types.releaseRuntime;

pub const StoredBuild = struct {
    image: storage.Content,
    interface: @FieldType(build_job.Compiled, "interface"),
    ports: @FieldType(build_job.Compiled, "ports"),
    controller: @FieldType(build_job.Compiled, "controller") = null,

    pub fn of(compiled: build_job.Compiled) StoredBuild {
        return .{
            .image = .of(compiled.image.bytes),
            .interface = compiled.interface,
            .ports = compiled.ports,
            .controller = compiled.controller,
        };
    }
};

pub fn Operations(comptime Types: type, comptime Self: type) type {
    return struct {
        const compatible = Controller.compatible;
        const compilerFact = compiler_ops.compilerFact;
        const compilerReference = compiler_ops.compilerReference;
        const record = Records.record;
        const replay = Records.replay;
        const requireCustody = Lifecycle.requireCustody;
        const retainCompilerFact = compiler_ops.retainCompilerFact;
        const store = Lifecycle.store;
        const workspaceCommit = Publication.workspaceCommit;
        const workspaceParentStopped = Access.workspaceParentStopped;
        const workspaceSnapshotAccess = Inspection.workspaceSnapshotAccess;
        const compiler_ops = @import("compiler_preparation.zig").Operations(Types, Self);
        const Controller = @import("controller_state.zig").Operations(Types, Self);
        const Lifecycle = @import("lifecycle.zig").Operations(Types, Self);
        const Records = @import("records.zig").Operations(Types, Self);
        const Tasks = @import("task_queries.zig").Operations(Types, Self);
        const Access = @import("workspace_access.zig").Operations(Types, Self);
        const Inspection = @import("workspace_inspection.zig").Operations(Types, Self);
        const Observations = @import("workspace_observations.zig").Operations(Types, Self);
        const Publication = @import("workspace_publication.zig").Operations(Types, Self);
        pub fn rememberRuntimeValidation(self: *Self, fact: CompilerFact) void {
            const stamp = store(self).contentStamp();
            if (self.checked_workspace_runtimes.get(fact) == stamp) return;
            self.checked_workspace_runtimes.put(self.allocator, fact, stamp) catch |err|
                switch (err) {
                    error.OutOfMemory => return,
                };
        }
        pub fn rememberWorkerValidation(
            self: *Self,
            a: std.mem.Allocator,
            prepared: []const u8,
            response: []const u8,
        ) void {
            const fact = build_job.validatedRuntime(a, prepared, response) catch return;
            rememberRuntimeValidation(self, fact orelse return);
        }
        fn retainValidatedRuntime(
            self: *Self,
            admitted: kosmos.RuntimeArtifact,
            manifest: kosmos.Manifest,
            fact: CompilerFact,
        ) !*task_types.RuntimeCache {
            try store(self).rememberValidation(
                self.allocator,
                &self.checked_workspace_runtimes,
                fact,
            );
            return retainExecutionRuntime(self, admitted, manifest);
        }
        pub fn cachedRuntime(self: *Self, identity: kosmos.Digest) ?*task_types.RuntimeCache {
            const cached = self.runtime_cache.find(identity) orelse return null;
            if (!store(self).acceptsValidation(cached.epoch)) return null;
            return cached;
        }
        pub fn admitExecutionRuntime(
            self: *Self,
            code: []const u8,
            reference: state.Reference,
        ) !kosmos.RuntimeArtifact {
            if (code.len != reference.bytes) return error.InvalidRuntime;
            const host = self.recordingHost();
            if (cachedRuntime(self, reference.digest)) |cached|
                return host.copyRuntime(cached.artifact);
            const admitted = try host.admitRuntime(self.allocator, code, reference.digest);
            if (comptime @import("builtin").is_test) self.execution_runtime_admissions += 1;
            return admitted;
        }
        pub fn retainExecutionRuntime(
            self: *Self,
            admitted: kosmos.RuntimeArtifact,
            manifest: kosmos.Manifest,
        ) !*task_types.RuntimeCache {
            const host = self.recordingHost();
            const identity = try host.artifactIdentity(admitted);
            if (cachedRuntime(self, identity)) |cached| return cached;
            const retained = try host.copyRuntime(admitted);
            const entry: task_types.RuntimeCache = .{
                .epoch = store(self).validationStamp(),
                .artifact = retained,
                .identity = identity,
                .guest = manifest.guest,
                .hooks = manifest.hooks,
            };
            return self.runtime_cache.put(host, entry);
        }
        pub fn warmExecutionRuntime(
            self: *Self,
            a: std.mem.Allocator,
            bytes: []const u8,
            reference: state.Reference,
        ) !void {
            const host = self.recordingHost();
            const admitted = try admitExecutionRuntime(self, bytes, reference);
            defer releaseRuntime(host, admitted);
            const manifest = try host.runtimeManifest(admitted, a);
            defer a.free(manifest.text);
            _ = try retainExecutionRuntime(self, admitted, manifest);
        }
        fn compileWorkspaceRuntime(
            self: *Self,
            image: []const u8,
            guest: state.Digest,
            hooks: wc.RuntimeHooks,
        ) ![]u8 {
            const instrumentation: kosmos.Instrumentation.Hooks = .{
                .control = hooks.control,
                .storage = hooks.storage,
            };
            for (self.runtime_cache.entries[0..self.runtime_cache.count]) |cached| {
                if (cached.compiled and store(self).acceptsValidation(cached.epoch) and
                    cached.guest != null and contracts.eql(cached.guest.?, guest) and
                    contracts.eql(cached.hooks, instrumentation))
                    return self.recordingHost().encodeRuntime(
                        cached.artifact,
                        self.allocator,
                    );
            }
            if (try preparedRuntime(self, image, instrumentation)) |bytes| return bytes;
            return kosmos.Compiler.compile(self.allocator, image, .{
                .hooks = instrumentation,
            });
        }
        fn preparedRuntime(
            self: *Self,
            image: []const u8,
            hooks: kosmos.Instrumentation.Hooks,
        ) !?[]u8 {
            const Key = struct {
                contract: contracts.Utf8,
                image: state.Reference,
                control: bool,
                storage: bool,
            };
            const key_bytes = try contracts.encodeOwned(Key, self.allocator, .{
                .contract = .{ .bytes = "protean-runtime-compile/1" },
                .image = compilerReference(image),
                .control = hooks.control,
                .storage = hooks.storage,
            });
            defer self.allocator.free(key_bytes);
            const key = storage.digest(key_bytes);
            if (self.preparations.lookup(key)) |outcome| return switch (outcome) {
                .bytes => |bytes| try self.allocator.dupe(u8, bytes),
                .refused => |refusal| refusal.raise(),
                .failed => null,
            };
            if (!self.preparations.deferring()) return null;
            self.preparations.request(key, .{ .compile = .{
                .image = image,
                .hooks = hooks,
                .checks = self.workChecks(),
            } }) catch |err| switch (err) {
                error.PreparationCapacity => return null,
                else => return err,
            };
            return error.PreparationPending;
        }
        pub fn runtimeCompilerFact(
            a: std.mem.Allocator,
            reference: state.Reference,
            validation: ?workspace.ValidationFact,
        ) !CompilerFact {
            const bytes = try contracts.encodeOwned(?workspace.ValidationFact, a, validation);
            defer a.free(bytes);
            return .{
                .kind = .runtime,
                .input = reference,
                .output = if (validation) |fact| fact.ancestor else .{
                    .digest = @splat(0),
                    .bytes = 0,
                },
                .context = storage.digest(bytes),
            };
        }
        pub fn validateRuntimeCompiler(
            self: *Self,
            a: std.mem.Allocator,
            reference: state.Reference,
            validation: ?workspace.ValidationFact,
            host: *kosmos.Host,
            admitted: kosmos.RuntimeArtifact,
            derived: bool,
            source: anytype,
        ) !void {
            const fact = try runtimeCompilerFact(a, reference, validation);
            if (try compilerFact(self, fact)) return;
            if (derived) {
                const declared = validation orelse return error.InvalidRuntime;
                const bytes = try source.object(a, declared.ancestor, null);
                defer a.free(bytes);
                if (host == self.recordingHost()) {
                    const checks = self.roots.checks();
                    const inspector = try build_job.inspectionHost(self.allocator, checks);
                    defer build_job.destroyHost(inspector);
                    const code = try source.object(a, reference, null);
                    defer a.free(code);
                    const copy = try inspector.admitRuntime(a, code, reference.digest);
                    defer releaseRuntime(inspector, copy);
                    try validateAgainst(self, inspector, a, copy, bytes, declared.ancestor.digest);
                } else {
                    try validateAgainst(self, host, a, admitted, bytes, declared.ancestor.digest);
                }
                if (comptime @TypeOf(source) == *storage.Store)
                    rememberRuntimeValidation(self, .derivedRuntime(
                        reference,
                        declared.ancestor,
                        declared.checker.bytes,
                    ));
            } else {
                if (validation != null) return error.InvalidRuntime;
                const approval = try host.approval(admitted, a);
                try host.validateRuntime(admitted, a, approval.policy());
            }
            try retainCompilerFact(self, fact);
        }
        fn validateAgainst(
            self: *Self,
            host: *kosmos.Host,
            a: std.mem.Allocator,
            candidate: kosmos.RuntimeArtifact,
            bytes: []const u8,
            expected: state.Digest,
        ) !void {
            const ancestor = try host.admitRuntime(a, bytes, expected);
            defer releaseRuntime(host, ancestor);
            if (comptime @import("builtin").is_test) self.runtime_compiler_validations += 1;
            try host.validateRuntimeAgainst(candidate, ancestor, a, .{});
        }
        pub fn workspaceRuntime(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            selector: state.Digest,
            program: ?state.Digest,
        ) !SelectedRuntime {
            return selectRuntime(self, a, task, selector, program, .execution, .preserve);
        }
        pub fn governedRuntime(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            selector: state.Digest,
            program: ?state.Digest,
        ) !SelectedRuntime {
            return selectRuntime(self, a, task, selector, program, .execution, .admit);
        }
        pub fn runtimeReference(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            selector: state.Digest,
            requested: ?state.Digest,
        ) !state.Reference {
            var saved = try findRuntimeRow(self, a, task, selector) orelse
                return error.CorruptState;
            defer saved.deinit();
            const guest = try runtimeGuest(self, a, saved.value, requested);
            try workspace.validateRuntimeBinding(a, saved.value, guest);
            return workspace.runtimeSelection(a, saved.value);
        }
        pub fn workspaceRuntimeMetadata(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            selector: state.Digest,
            program: ?state.Digest,
        ) !SelectedRuntime {
            return selectRuntime(self, a, task, selector, program, .inspection, .preserve);
        }
        pub fn findRuntimeRow(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            selector: state.Digest,
        ) !?contracts.Decoded(workspace.Runtime) {
            for ([_]bool{ false, true }) |legacy| {
                const key = if (legacy) try workspace.custodyId(a, task, selector) else selector;
                const bytes = try store(self).recordBytes(
                    a,
                    "workspace_runtime",
                    key,
                    task,
                ) orelse continue;
                defer a.free(bytes);
                var saved = try contracts.decodeOwned(workspace.Runtime, a, bytes);
                errdefer saved.deinit();
                const selected = try workspace.runtimeSelection(a, saved.value);
                if (!contracts.eql(saved.value.id, key) or !contracts.eql(saved.value.task, task) or
                    !contracts.eql(selected.digest, selector)) return error.InvalidRuntime;
                return saved;
            }
            return null;
        }
        fn runtimeGuest(
            self: *Self,
            a: std.mem.Allocator,
            row: workspace.Runtime,
            requested: ?state.Digest,
        ) !state.Digest {
            var program = try workspaceProgram(self, a, row.task, row.program);
            defer program.deinit();
            const image = program.value.description.image;
            if (requested) |id| if (!contracts.eql(id, row.program)) {
                var other = try workspaceProgram(self, a, row.task, id);
                defer other.deinit();
                if (!contracts.eql(other.value.description.image, image))
                    return error.InvalidRuntime;
            };
            if (row.validation) |fact| if (!contracts.eql(fact.guest, image))
                return error.InvalidRuntime;
            return admittedGuestIdentity(self, a, image);
        }
        pub fn admittedGuestIdentity(
            self: *Self,
            a: std.mem.Allocator,
            image: state.Reference,
        ) !state.Digest {
            const bytes = try store(self).object(a, image, null);
            defer a.free(bytes);
            const guest = try data.program_image.Admitted.decode(a, bytes);
            defer guest.deinit();
            return guest.identity();
        }
        fn checkRuntimeFact(
            self: *Self,
            row: workspace.Runtime,
            fact: CompilerFact,
            host: *kosmos.Host,
            admitted: kosmos.RuntimeArtifact,
            derived: bool,
        ) !void {
            if (store(self).acceptsValidation(self.checked_workspace_runtimes.get(fact))) return;
            try validateRuntimeCompiler(
                self,
                self.allocator,
                row.artifact,
                row.validation,
                host,
                admitted,
                derived,
                store(self),
            );
            if (store(self).transaction) return;
            try store(self).rememberValidation(
                self.allocator,
                &self.checked_workspace_runtimes,
                fact,
            );
        }
        pub fn selectRuntime(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            selector: state.Digest,
            requested: ?state.Digest,
            use: task_types.RuntimeUse,
            comptime decision: task_types.Decision,
        ) !SelectedRuntime {
            var saved = try findRuntimeRow(self, a, task, selector) orelse
                return error.CorruptState;
            errdefer saved.deinit();
            const row = saved.value;
            const guest = try runtimeGuest(self, a, row, requested);
            try workspace.validateRuntimeBinding(a, row, guest);
            const cached = if (cachedRuntime(self, row.artifact.digest)) |entry|
                entry.artifact
            else
                null;
            const isolated = use.isolated() and cached == null;
            const host = if (isolated)
                try build_job.inspectionHost(self.allocator, self.roots.checks())
            else
                self.recordingHost();
            errdefer if (isolated) build_job.destroyHost(host);
            const admitted = if (cached) |artifact| try host.copyRuntime(artifact) else fresh: {
                const bytes = try store(self).object(a, row.artifact, null);
                defer a.free(bytes);
                if (!use.isolated())
                    break :fresh try admitExecutionRuntime(self, bytes, row.artifact);
                break :fresh try host.admitRuntime(self.allocator, bytes, row.artifact.digest);
            };
            errdefer releaseRuntime(host, admitted);
            const manifest = try host.runtimeManifest(admitted, a);
            defer a.free(manifest.text);
            try checkRuntimeGuest(manifest, guest);
            if (decision == .admit) try Observations.requireSemanticPolicy(
                self,
                try host.approvedRootIdentity(admitted),
                kosmos.Compiler.checker_identity,
            );
            const fact = try selectionCompilerFact(a, row.artifact, row.validation);
            if (manifest.lineage != null) {
                try validateDerivedRuntime(self, a, row);
            } else if (row.validation != null) return error.InvalidRuntime;
            try checkRuntimeFact(self, row, fact, host, admitted, manifest.lineage != null);
            if (!use.isolated()) {
                const retained = try retainValidatedRuntime(self, admitted, manifest, fact);
                retained.epoch = store(self).validationStamp();
                retained.selection = .{
                    .task = task,
                    .reference = try workspace.runtimeSelection(a, row),
                    .root = try host.approvedRootIdentity(admitted),
                };
            }
            return .{
                .record = saved,
                .host = host,
                .admitted = admitted,
                .guest = guest,
                .hooks = manifest.hooks,
                .owns_host = isolated,
            };
        }
        pub fn selectionCompilerFact(
            a: std.mem.Allocator,
            reference: state.Reference,
            validation: ?workspace.ValidationFact,
        ) !CompilerFact {
            if (validation) |v| return .derivedRuntime(reference, v.ancestor, v.checker.bytes);
            return runtimeCompilerFact(a, reference, null);
        }
        fn checkRuntimeGuest(manifest: kosmos.Manifest, guest: state.Digest) !void {
            if (!same(manifest.horos_package, kosmos.Compiler.horos_package))
                return error.InvalidRuntime;
            if (manifest.guest) |bound| {
                if (!contracts.eql(bound, guest)) return error.InvalidRuntime;
            } else {
                if (manifest.specialization != null) return error.InvalidRuntime;
                if (manifest.lineage) |lineage|
                    if (lineage.input != .program_and_initial) return error.InvalidRuntime;
            }
        }
        fn validateDerivedRuntime(
            self: *Self,
            a: std.mem.Allocator,
            value: workspace.Runtime,
        ) !void {
            const fact = value.validation orelse return error.InvalidRuntime;
            if (fact.version != 1) return error.InvalidRuntime;
            var candidate = try Observations.retainedCandidate(
                self,
                a,
                value.task,
                fact.candidate.digest,
            );
            defer candidate.deinit();
            const d = candidate.value.description;
            if (!std.meta.eql(candidate.value.artifact, fact.candidate) or
                !std.meta.eql(d.code, value.artifact) or
                !std.meta.eql(d.ancestor, fact.ancestor) or !std.meta.eql(d.root, fact.root) or
                !std.meta.eql(d.guest, fact.guest) or !same(d.checker.bytes, fact.checker.bytes))
                return error.InvalidRuntime;
        }
        pub fn workspaceRuntimeObservation(
            self: *Self,
            a: std.mem.Allocator,
            saved: workspace.Runtime,
        ) !json.Value {
            const reference = try workspace.runtimeSelection(a, saved);
            var selected = try workspaceRuntimeMetadata(
                self,
                a,
                saved.task,
                reference.digest,
                saved.program,
            );
            defer selected.deinit();
            if (!data.record.equal(workspace.Runtime, saved, selected.record.value))
                return error.InvalidRuntime;
            const manifest = try selected.host.runtimeManifest(selected.admitted, a);
            defer a.free(manifest.text);
            var result = json.object();
            try json.put(
                a,
                &result,
                "runtime",
                try values.toJson(wc.Ref, a, try wp.reference(a, .runtime, reference.digest)),
            );
            try json.put(
                a,
                &result,
                "origin_program",
                try values.toJson(wc.Ref, a, try wp.reference(a, .program, saved.program)),
            );
            try workspaceRuntimeDetails(a, &result, saved, manifest, selected.guest);
            return result;
        }
        fn workspaceRuntimeDetails(
            a: std.mem.Allocator,
            result: *json.Value,
            saved: workspace.Runtime,
            manifest: kosmos.Manifest,
            guest: state.Digest,
        ) !void {
            try json.put(
                a,
                result,
                "guest",
                json.string(try a.dupe(u8, &std.fmt.bytesToHex(guest, .lower))),
            );
            try json.put(
                a,
                result,
                "source",
                json.string(try a.dupe(u8, &std.fmt.bytesToHex(manifest.source, .lower))),
            );
            try json.put(
                a,
                result,
                "base",
                json.string(try a.dupe(u8, manifest.requirements.base)),
            );
            try json.put(
                a,
                result,
                "admission",
                json.string(try a.dupe(u8, manifest.requirements.admission)),
            );
            try json.put(
                a,
                result,
                "bridge",
                json.string(try a.dupe(u8, manifest.requirements.bridge)),
            );
            try json.put(a, result, "artifact_bytes", try json.number(a, saved.artifact.bytes));
            try json.put(a, result, "code_bytes", try json.number(a, manifest.code_bytes));
            try json.put(
                a,
                result,
                "approval",
                json.string("exact-source-and-independent-derivation"),
            );
            try json.put(a, result, "hydration", json.string("canonical-guest-cut"));
            try json.put(
                a,
                result,
                "hooks",
                try values.toJson(kosmos.Instrumentation.Hooks, a, manifest.hooks),
            );
            try json.put(
                a,
                result,
                "trace_failure_policy",
                json.string("publication-fences-owner-and-retains-prior-durable-cut"),
            );
        }
        pub fn workspaceSpecialize(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            task_id: state.TaskId,
            program_id: state.Digest,
        ) !Admission {
            return workspaceSpecializeWithHooks(self, a, operation_id, task_id, program_id, .{});
        }
        pub fn workspaceSpecializeWithHooks(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            task_id: state.TaskId,
            program_id: state.Digest,
            hooks: wc.RuntimeHooks,
        ) !Admission {
            const request = try operation(workspace.SpecializeRequest, a, .{
                .task = task_id,
                .program = program_id,
                .hooks = hooks,
            });
            if (try replay(self, a, operation_id, request)) |prior| return prior;
            try requireCustody(self, a, task_id, null);
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            if (workspaceParentStopped(self, parent.value)) return error.InvalidState;
            var program = try workspaceProgram(self, a, task_id, program_id);
            defer program.deinit();
            const image =
                try store(self).object(a, program.value.description.image, null);
            defer a.free(image);
            const guest = try data.program_image.Admitted.decode(a, image);
            defer guest.deinit();
            // Compiler and proof scratch ends before the next phase. Keeping it
            // in the caller's response arena retains completed work, including
            // independently decoded proofs, until that entire request ends.
            if (store(self).transaction) return error.CompilerPreparationRequired;
            const bytes = try compileWorkspaceRuntime(self, image, guest.identity(), hooks);
            defer self.allocator.free(bytes);
            try retainCompiledRuntime(self, a, bytes);
            try store(self).begin();
            defer store(self).rollback();
            const artifact = try store(self).putObject(bytes);
            const saved = try storeBoundRuntime(
                self,
                a,
                task_id,
                program_id,
                artifact,
                guest.identity(),
                null,
            );
            const record_bytes = try contracts.encodeOwned(workspace.Runtime, a, saved);
            defer a.free(record_bytes);
            const observation = try store(self).putObject(record_bytes);
            return workspaceCommit(
                self,
                a,
                parent.value,
                operation_id,
                request,
                (try workspace.runtimeSelection(a, saved)).digest,
                .runtime,
                observation,
                .{ .specialize = .{ .program = program_id, .hooks = hooks } },
            );
        }
        fn retainCompiledRuntime(self: *Self, a: std.mem.Allocator, bytes: []const u8) !void {
            const host = self.recordingHost();
            const reference = compilerReference(bytes);
            const admitted = try admitExecutionRuntime(self, bytes, reference);
            defer releaseRuntime(host, admitted);
            try validateRuntimeCompiler(
                self,
                self.allocator,
                reference,
                null,
                host,
                admitted,
                false,
                store(self),
            );
            const manifest = try host.runtimeManifest(admitted, a);
            defer a.free(manifest.text);
            const retained = try retainValidatedRuntime(
                self,
                admitted,
                manifest,
                try runtimeCompilerFact(a, reference, null),
            );
            retained.epoch = store(self).validationStamp();
            retained.compiled = true;
        }
        fn existingBoundRuntime(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            program: state.Digest,
            code: state.Reference,
            guest: state.Digest,
            validation: ?workspace.ValidationFact,
        ) !?workspace.Runtime {
            const binding = workspace.runtimeBinding(task, code, guest);
            const id = storage.digest(&binding);
            const legacy = try workspace.custodyId(a, task, code.digest);
            for ([2]state.Digest{ id, legacy }) |key| {
                const bytes = try store(self).recordBytes(
                    a,
                    "workspace_runtime",
                    key,
                    task,
                ) orelse continue;
                defer a.free(bytes);
                var saved = try contracts.decodeOwned(workspace.Runtime, a, bytes);
                defer saved.deinit();
                const row = saved.value;
                if (!contracts.eql(row.id, key) or !contracts.eql(row.task, task) or
                    !contracts.eql(row.artifact, code)) return error.InvalidRuntime;
                const bound = try runtimeGuest(self, a, row, null);
                try workspace.validateRuntimeBinding(a, row, bound);
                if (contracts.eql(key, legacy) and !contracts.eql(bound, guest)) continue;
                if (!contracts.eql(bound, guest)) return error.InvalidRuntime;
                var expected = validation;
                if (expected) |*v| if (row.validation) |old| {
                    v.candidate = old.candidate;
                };
                if (!data.record.equal(?workspace.ValidationFact, expected, row.validation))
                    return error.InvalidRuntime;
                if (row.validation != null) {
                    try validateDerivedRuntime(self, a, row);
                } else {
                    var selected = try workspaceRuntimeMetadata(
                        self,
                        a,
                        task,
                        (try workspace.runtimeSelection(a, row)).digest,
                        program,
                    );
                    selected.deinit();
                }
                var result = row;
                if (result.validation) |*v| v.checker = validation.?.checker;
                return result;
            }
            return null;
        }
        pub fn storeBoundRuntime(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            program: state.Digest,
            code: state.Reference,
            guest: state.Digest,
            validation: ?workspace.ValidationFact,
        ) !workspace.Runtime {
            if (try existingBoundRuntime(self, a, task, program, code, guest, validation)) |row| {
                if (!contracts.eql(try workspace.runtimeSelection(a, row), code)) return row;
                return insertBoundRuntime(self, task, row.program, code, guest, row.validation);
            }
            return insertBoundRuntime(self, task, program, code, guest, validation);
        }
        fn insertBoundRuntime(
            self: *Self,
            task: state.TaskId,
            program: state.Digest,
            code: state.Reference,
            guest: state.Digest,
            validation: ?workspace.ValidationFact,
        ) !workspace.Runtime {
            const binding = workspace.runtimeBinding(task, code, guest);
            const reference = try store(self).putObject(&binding);
            const row: workspace.Runtime = .{
                .id = reference.digest,
                .task = task,
                .program = program,
                .artifact = code,
                .validation = validation,
            };
            try store(self).createRecord(workspace.Runtime, "workspace_runtime", row.id, task, row);
            return row;
        }
        pub fn workspaceInstallRoot(
            self: *Self,
            a: std.mem.Allocator,
            task: state.TaskId,
            program_id: state.Digest,
            bytes: []const u8,
            expected: state.Digest,
        ) !state.Reference {
            try Lifecycle.allowed(self);
            if (self.workspace_replay != null) return error.InvalidState;
            try requireCustody(self, a, task, null);
            var parent = try self.task(a, task);
            defer parent.deinit();
            if (workspaceParentStopped(self, parent.value)) return error.InvalidState;
            try Observations.requireSemanticPolicy(
                self,
                expected,
                kosmos.Compiler.checker_identity,
            );
            var program = try workspaceProgram(self, a, task, program_id);
            defer program.deinit();
            const guest = try admittedGuestIdentity(self, a, program.value.description.image);
            const host = self.recordingHost();
            const admitted = try host.admitRuntime(self.allocator, bytes, expected);
            defer releaseRuntime(host, admitted);
            const manifest = try host.runtimeManifest(admitted, a);
            defer a.free(manifest.text);
            if (manifest.guest != null or manifest.specialization != null or
                manifest.lineage != null or
                !same(manifest.horos_package, kosmos.Compiler.horos_package))
                return error.InvalidRuntime;
            const approval = try host.approval(admitted, a);
            try host.validateRuntime(admitted, a, approval.policy());
            const artifact: state.Reference = .{ .digest = expected, .bytes = bytes.len };
            _ = try retainValidatedRuntime(self, admitted, manifest, try runtimeCompilerFact(
                a,
                artifact,
                null,
            ));
            const existing = try existingBoundRuntime(
                self,
                a,
                task,
                program_id,
                artifact,
                guest,
                null,
            );
            if (existing) |row| {
                const reference = try workspace.runtimeSelection(a, row);
                if (!contracts.eql(reference, artifact)) return reference;
            }
            const origin = if (existing) |row| row.program else program_id;
            try store(self).begin();
            defer store(self).rollback();
            _ = try store(self).putContent(.{ .bytes = bytes, .reference = artifact });
            const row = try insertBoundRuntime(self, task, origin, artifact, guest, null);
            const selection = try workspace.runtimeSelection(a, row);
            try self.namespace.commit("workspace-runtime-root");
            return selection;
        }
        pub fn runtimeWork(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            expected: wc.Expected,
        ) !contracts.Decoded(workspace.Work) {
            try requireCustody(self, a, task_id, try wp.identity(expected.work, .work));
            var work = try workspaceWork(self, a, task_id, try wp.identity(expected.work, .work));
            errdefer work.deinit();
            if (work.value.execution_revision != expected.execution_revision or
                work.value.control_revision != expected.control_revision)
                return error.StaleRevision;
            if (work.value.current_occurrence) |id| {
                var pending =
                    try record(self, occurrence.Occurrence, a, "occurrence", id, task_id);
                defer pending.deinit();
                if (pending.value.state == .dispatching or pending.value.state == .unknown)
                    return error.UnresolvedDelivery;
            }
            return work;
        }
        pub fn workspaceProgram(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            program_id: state.Digest,
        ) !contracts.Decoded(workspace.Program) {
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            try compatible(self, parent.value);
            const custody_id = try workspaceContentCustody(a, task_id, program_id);
            const bytes = (try store(self).recordBytes(
                a,
                "workspace_program",
                custody_id,
                task_id,
            )) orelse return error.ArtifactUnavailable;
            defer a.free(bytes);
            var saved = try contracts.decodeOwned(workspace.Program, a, bytes);
            errdefer saved.deinit();
            if (!std.meta.eql(saved.value.id, custody_id) or
                !std.meta.eql(saved.value.artifact.digest, program_id) or
                !std.meta.eql(saved.value.task, task_id))
                return error.CorruptState;
            const encoded =
                try contracts.encodeOwned(workspace.ProgramArtifact, a, saved.value.description);
            defer a.free(encoded);
            if (!std.meta.eql(storage.digest(encoded), saved.value.artifact.digest) or
                encoded.len != saved.value.artifact.bytes) return error.CorruptState;
            if (saved.value.description.catalog) |catalog| try workspaceSnapshotAccess(
                parent.value,
                catalog,
            );
            try validateWorkspaceProgram(self, a, saved.value);
            return saved;
        }
        pub fn workspaceContentCustody(
            a: std.mem.Allocator,
            task_id: state.TaskId,
            program_id: state.Digest,
        ) !state.Digest {
            return workspace.custodyId(a, task_id, program_id);
        }
        fn validateWorkspaceProgram(
            self: *Self,
            a: std.mem.Allocator,
            saved: workspace.Program,
        ) !void {
            if (self.checked_workspace_programs.get(
                saved.artifact.digest,
            )) |epoch| if (store(self).acceptsValidation(epoch)) return;
            try validateProgramCompiler(self, a, saved, store(self));
            try store(self).rememberValidation(
                self.allocator,
                &self.checked_workspace_programs,
                saved.artifact.digest,
            );
        }
        pub fn validateProgramCompiler(
            self: *Self,
            a: std.mem.Allocator,
            saved: workspace.Program,
            objects: anytype,
        ) !void {
            const artifact = saved.description;
            try validateCompilerArtifact(a, saved, artifact);
            if (try validateSeedProgram(self, a, artifact)) return;
            const context: state.Digest = if (artifact.controller != null) blk: {
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                const scratch = arena.allocator();
                const frozen_contract = try controllerContract(self, scratch);
                break :blk storage.digest(
                    try contracts.encodeOwned(
                        contracts.controller.Contract,
                        scratch,
                        frozen_contract,
                    ),
                );
            } else @splat(0);
            const fact: CompilerFact = .{
                .kind = .program,
                .input = saved.artifact,
                .output = artifact.image,
                .context = context,
            };
            if (comptime @TypeOf(objects) == *storage.Store) {
                const stamp = self.checked_workspace_programs.get(saved.artifact.digest);
                if (objects == store(self) and store(self).acceptsValidation(stamp))
                    return retainCompilerFact(self, fact);
            }
            if (try compilerFact(self, fact)) return;
            const source = try objects.object(a, artifact.source, null);
            defer a.free(source);
            var diagnostic: construction.Diagnostic = .{};
            var built = try workspaceCompileFrom(
                self,
                self.allocator,
                source,
                artifact.source_kind,
                artifact.catalog,
                artifact.exposures.items,
                if (artifact.controller != null) .controller else .computation,
                &diagnostic,
                objects,
            );
            defer built.deinit();
            try validateCompiledArtifact(a, artifact, built);
            try retainCompilerFact(self, fact);
        }
        pub fn workspaceWork(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work_id: state.Digest,
        ) !contracts.Decoded(workspace.Work) {
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            try compatible(self, parent.value);
            return retainedWorkspaceWork(self, a, task_id, work_id);
        }
        pub fn retainedWorkspaceWork(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            work_id: state.Digest,
        ) !contracts.Decoded(workspace.Work) {
            const bytes = (try store(self).recordBytes(
                a,
                "workspace_work",
                work_id,
                task_id,
            )) orelse return error.ArtifactUnavailable;
            defer a.free(bytes);
            var saved = try contracts.decodeOwned(workspace.Work, a, bytes);
            errdefer saved.deinit();
            if (saved.value.version != 3 or !std.meta.eql(saved.value.id, work_id) or
                !std.meta.eql(saved.value.task, task_id)) return error.CorruptState;
            return saved;
        }
        pub fn workspaceBuild(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            task_id: state.TaskId,
            source: []const u8,
            diagnostic: *construction.Diagnostic,
        ) !Admission {
            // The compilation result stays local until the same transaction admits
            // its complete dependency closure, custody and acknowledgment.
            return workspaceBuildKind(
                self,
                a,
                operation_id,
                task_id,
                source,
                .source_records,
                null,
                &.{},
                .computation,
                diagnostic,
            );
        }
        pub fn controllerContract(
            self: *Self,
            a: std.mem.Allocator,
        ) !contracts.controller.Contract {
            var imports: std.ArrayList(contracts.controller.Signature) = .empty;
            defer imports.deinit(a);
            errdefer for (imports.items) |item| if (item.native_result != null) a.free(
                item.result.bytes,
            );
            for (self.handlers.entries) |entry|
                if (entry.declaration.controller_import) |imported| {
                    try imports.ensureUnusedCapacity(a, 1);
                    imports.appendAssumeCapacity(.{
                        .import = imported,
                        .payload = .{ .bytes = entry.payload_schema },
                        .result = .{
                            .bytes = if (imported ==
                                .deliberate) try construction.controller.replySchema(
                                a,
                                entry.resume_schema,
                            ) else entry.resume_schema,
                        },
                        .native_result = if (imported == .deliberate) .{
                            .bytes = entry.resume_schema,
                        } else null,
                    });
                };
            const result = try values.schemaBytes(Types.Output, a);
            errdefer a.free(result);
            const failure = try values.schemaBytes(Types.Failure, a);
            errdefer a.free(failure);
            return .{
                .result = .{ .bytes = result },
                .failure = .{ .bytes = failure },
                .imports = .{ .items = try imports.toOwnedSlice(a) },
            };
        }
        fn workspaceCompile(
            self: *Self,
            a: std.mem.Allocator,
            source: []const u8,
            kind: @FieldType(workspace.ProgramArtifact, "source_kind"),
            catalog: ?state.Reference,
            exposures: []const wc.Exposure,
            role: wc.ProgramRole,
            diagnostic: *construction.Diagnostic,
        ) !construction.Built {
            if (store(self).transaction) return error.CompilerPreparationRequired;
            return workspaceCompileFrom(
                self,
                a,
                source,
                kind,
                catalog,
                exposures,
                role,
                diagnostic,
                store(self),
            );
        }
        fn workspaceCompileFrom(
            self: *Self,
            a: std.mem.Allocator,
            source: []const u8,
            kind: @FieldType(workspace.ProgramArtifact, "source_kind"),
            catalog: ?state.Reference,
            exposures: []const wc.Exposure,
            role: wc.ProgramRole,
            diagnostic: *construction.Diagnostic,
            objects: anytype,
        ) !construction.Built {
            if (store(self).transaction) return error.CompilerPreparationRequired;
            if (role == .controller) {
                if (kind != .source_records or catalog != null or exposures.len != 0)
                    return error.InvalidConstruction;
                const contract = try controllerContract(self, a);
                defer {
                    a.free(contract.result.bytes);
                    a.free(contract.failure.bytes);
                    for (contract.imports.items) |item| if (item.native_result != null) a.free(
                        item.result.bytes,
                    );
                    a.free(contract.imports.items);
                }
                return construction.buildController(a, source, contract, null, diagnostic);
            }
            if (kind == .instrument_model or kind == .instrument_snapshot) {
                if (!same(source, instrument.identity) or catalog != null or exposures.len != 0)
                    return error.InvalidConstruction;
                return instrument.build(a, if (kind == .instrument_model) .model else .snapshot);
            }
            if (kind == .source_records) {
                if (catalog != null) return error.InvalidConstruction;
                return construction.buildExposed(a, source, exposures, null, diagnostic);
            }
            if (kind == .source_derivation) {
                if (catalog != null) return error.InvalidConstruction;
                return construction.buildDerived(a, source, exposures, null, diagnostic);
            }
            if (exposures.len != 0) return error.InvalidExposure;
            diagnostic.phase = .authority;
            const ref = catalog orelse return error.UnavailableCatalog;
            const bytes = try objects.object(a, ref, null);
            defer a.free(bytes);
            diagnostic.phase = .compilation;
            const built = try construction.buildComponent(a, bytes, source);
            diagnostic.phase = .complete;
            return built;
        }
        pub fn workspaceBuildKind(
            self: *Self,
            a: std.mem.Allocator,
            operation_id: []const u8,
            task_id: state.TaskId,
            source: []const u8,
            source_kind: wc.SourceKind,
            catalog: ?state.Reference,
            exposures: []const wc.Exposure,
            role: wc.ProgramRole,
            diagnostic: *construction.Diagnostic,
        ) !Admission {
            var parent = try self.task(a, task_id);
            defer parent.deinit();
            try compatible(self, parent.value);
            const Request = workspace.BuildRequest;
            const request = try operation(Request, a, .{
                .task = task_id,
                .source = .{ .bytes = source },
                .source_kind = source_kind,
                .catalog = catalog,
                .exposures = .{ .items = exposures },
                .role = role,
            });
            if (try replay(self, a, operation_id, request)) |prior| return prior;
            try requireCustody(self, a, task_id, null);
            if (workspaceParentStopped(self, parent.value)) return error.InvalidState;
            if (catalog) |ref| try workspaceSnapshotAccess(parent.value, ref);
            var built = try workspaceCompile(
                self,
                a,
                source,
                @fromBackingInt(@intCast(@backingInt(source_kind))),
                catalog,
                exposures,
                role,
                diagnostic,
            );
            defer built.deinit();
            try store(self).begin();
            defer store(self).rollback();
            const saved = try workspaceStoreProgram(self, a, task_id, .of(source), @fromBackingInt(
                @intCast(@backingInt(source_kind)),
            ), catalog, exposures, .{
                .image = .of(built.image),
                .interface = built.interface,
                .ports = .{ .items = built.ports },
                .controller = built.controller,
            });
            const admitted = try workspaceCommit(
                self,
                a,
                parent.value,
                operation_id,
                request,
                saved.digest,
                .program,
                saved,
                .build,
            );
            try store(self).rememberValidation(
                self.allocator,
                &self.checked_workspace_programs,
                saved.digest,
            );
            return admitted;
        }
        pub fn workspaceStoreProgram(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            source: storage.Content,
            source_kind: @FieldType(workspace.ProgramArtifact, "source_kind"),
            catalog: ?state.Reference,
            exposures: []const wc.Exposure,
            built: StoredBuild,
        ) !state.Reference {
            const ports = try a.alloc(workspace.PortInterface, built.ports.items.len);
            defer a.free(ports);
            var controller_schemas: std.ArrayList(state.Reference) = .empty;
            defer controller_schemas.deinit(a);
            if (built.controller) |descriptor| {
                const schemas =
                    try @import("../controller_construction.zig").schemas(a, descriptor);
                defer a.free(schemas);
                for (schemas) |schema| try controller_schemas.append(
                    a,
                    try store(self).putObject(schema),
                );
            }
            for (built.ports.items, ports) |port, *out| out.* = .{
                .identity = port.identity,
                .class = port.class,
                .argument = try store(self).putObject(port.argument.bytes),
                .observation = try store(self).putObject(port.observation.bytes),
                .payload = try store(self).putObject(port.payload.bytes),
                .command = try store(self).putObject(port.command.bytes),
            };
            const artifact: workspace.ProgramArtifact = .{
                .source = try store(self).putContent(source),
                .source_kind = source_kind,
                .construction_contract = try name(
                    if (built.controller !=
                        null) contracts.controller.identity else switch (source_kind) {
                        .source_records => @import("../source_records.zig").identity,
                        .source_derivation => @import("../source_records.zig").derivation_identity,
                        .component_recipe => construction.component_identity,
                        .instrument_model, .instrument_snapshot => instrument.identity,
                    },
                ),
                .authoring_identity = storage.digest(kosmos.Compiler.horos_package),
                .image = try store(self).putContent(built.image),
                .input_schema = try store(self).putObject(built.interface.input.bytes),
                .result_schema = try store(self).putObject(built.interface.output.bytes),
                .failure_schema = try store(self).putObject(built.interface.failure.bytes),
                .catalog = catalog,
                .exposures = .{ .items = exposures },
                .ports = .{ .items = ports },
                .controller = built.controller,
                .controller_schemas = .{ .items = controller_schemas.items },
            };
            return storeProgramCustody(self, a, task_id, artifact);
        }
        fn validateCompilerArtifact(
            a: std.mem.Allocator,
            saved: workspace.Program,
            artifact: workspace.ProgramArtifact,
        ) !void {
            const artifact_bytes =
                try contracts.encodeOwned(workspace.ProgramArtifact, a, artifact);
            defer a.free(artifact_bytes);
            if (!std.meta.eql(saved.artifact, compilerReference(artifact_bytes)))
                return error.InvalidArchive;
            const contract =
                if (artifact.controller !=
                null) contracts.controller.identity else switch (artifact.source_kind) {
                    .source_records => @import("../source_records.zig").identity,
                    .source_derivation => @import("../source_records.zig").derivation_identity,
                    .component_recipe => construction.component_identity,
                    .instrument_model, .instrument_snapshot => instrument.identity,
                };
            if (artifact.version != 2 or !same(artifact.construction_contract.bytes, contract) or
                !std.meta.eql(
                    artifact.authoring_identity,
                    storage.digest(kosmos.Compiler.horos_package),
                )) return error.IncompatibleProfile;
            if (artifact.controller) |descriptor| {
                const schemas =
                    try @import("../controller_construction.zig").schemas(a, descriptor);
                defer a.free(schemas);
                if (schemas.len != artifact.controller_schemas.items.len) return error.CorruptState;
                for (schemas, artifact.controller_schemas.items) |schema, ref|
                    if (ref.bytes != schema.len or
                        !std.meta.eql(ref.digest, storage.digest(schema)))
                        return error.CorruptState;
            } else if (artifact.controller_schemas.items.len != 0) return error.CorruptState;
        }
        fn validateSeedProgram(
            self: *Self,
            a: std.mem.Allocator,
            artifact: workspace.ProgramArtifact,
        ) !bool {
            if (self.application.controller) |seed| {
                if (std.meta.eql(artifact.source, seed.source.reference) and
                    std.meta.eql(artifact.image, self.application.image.reference))
                {
                    if (artifact.source_kind != .source_records or
                        artifact.catalog != null or
                        artifact.exposures.items.len != 0 or
                        artifact.ports.items.len != 0 or
                        artifact.controller == null)
                        return error.CorruptState;
                    const descriptor = try contracts.encodeOwned(
                        contracts.controller.Descriptor,
                        a,
                        artifact.controller.?,
                    );
                    defer a.free(descriptor);
                    if (!same(descriptor, seed.descriptor)) return error.CorruptState;
                    if (comptime @hasDecl(Types, "ControllerInput")) {
                        inline for (.{
                            .{ artifact.input_schema, Types.ControllerInput },
                            .{ artifact.result_schema, Types.Output },
                            .{ artifact.failure_schema, Types.Failure },
                        }) |pair| {
                            const schema = try values.schemaBytes(pair[1], a);
                            defer a.free(schema);
                            if (pair[0].bytes != schema.len or !std.meta.eql(
                                pair[0].digest,
                                storage.digest(schema),
                            )) return error.CorruptState;
                        }
                    } else return error.CorruptState;
                    return true;
                }
            }

            return false;
        }
        fn validateCompiledArtifact(
            a: std.mem.Allocator,
            artifact: workspace.ProgramArtifact,
            built: anytype,
        ) !void {
            inline for (.{
                .{ artifact.image, built.image },
                .{ artifact.input_schema, built.interface.input.bytes },
                .{ artifact.result_schema, built.interface.output.bytes },
                .{ artifact.failure_schema, built.interface.failure.bytes },
            }) |pair| {
                if (pair[0].bytes != pair[1].len or !std.meta.eql(
                    pair[0].digest,
                    storage.digest(pair[1]),
                )) return error.CorruptState;
            }
            if (built.ports.len != artifact.ports.items.len) return error.CorruptState;
            for (built.ports, artifact.ports.items) |actual, declared| {
                if (!same(actual.identity.bytes, declared.identity.bytes) or
                    actual.class != declared.class) return error.CorruptState;
                inline for (.{ "argument", "observation", "payload", "command" }) |field| {
                    const bytes = @field(actual, field).bytes;
                    const ref = @field(declared, field);
                    if (ref.bytes != bytes.len or !std.meta.eql(ref.digest, storage.digest(bytes)))
                        return error.CorruptState;
                }
            }
            const actual_controller =
                try contracts.encodeOwned(?contracts.controller.Descriptor, a, built.controller);
            defer a.free(actual_controller);
            const declared_controller =
                try contracts.encodeOwned(?contracts.controller.Descriptor, a, artifact.controller);
            defer a.free(declared_controller);
            if (!same(actual_controller, declared_controller)) return error.CorruptState;
        }
        fn storeProgramCustody(
            self: *Self,
            a: std.mem.Allocator,
            task_id: state.TaskId,
            artifact: workspace.ProgramArtifact,
        ) !state.Reference {
            const bytes = try contracts.encodeOwned(workspace.ProgramArtifact, a, artifact);
            defer a.free(bytes);
            const reference = try store(self).putObject(bytes);
            const id = try workspaceContentCustody(a, task_id, reference.digest);
            const saved: workspace.Program = .{
                .id = id,
                .task = task_id,
                .artifact = reference,
                .description = artifact,
            };
            if (try store(self).recordBytes(a, "workspace_program", id, task_id)) |prior| {
                defer a.free(prior);
                const expected = try contracts.encodeOwned(workspace.Program, a, saved);
                defer a.free(expected);
                if (!same(prior, expected)) return error.CorruptState;
            } else try store(self).createRecord(
                workspace.Program,
                "workspace_program",
                id,
                task_id,
                saved,
            );
            return reference;
        }
    };
}
