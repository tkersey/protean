const std = @import("std");
const raw = @import("raw_kosmos");

pub const Report = struct {
    failure: anyerror,
    reason: ?[]const u8 = null,

    pub fn name(self: Report) []const u8 {
        return @errorName(self.failure);
    }

    pub fn validate(code: ?[]const u8, has_reason: bool) error{InvalidArchive}!void {
        if (!has_reason) return;
        const text = code orelse return error.InvalidArchive;
        for (@typeInfo(raw.Error).error_set.error_names.?) |entry| {
            if (std.mem.eql(u8, text, entry)) return;
        }
        return error.InvalidArchive;
    }
};

pub const Scope = struct {
    threadlocal var active: ?*Scope = null;
    failure: ?raw.Error = null,
    capture_allocation: bool = false,
    reason: ?[]const u8 = null,

    fn Tracked(comptime T: type) type {
        const result = @typeInfo(T).error_union;
        const Errors = result.error_set || error{CapturedWorkspaceRefusal};
        return Errors!result.payload;
    }

    fn track(result: anytype) Tracked(@TypeOf(result)) {
        return result catch |err| {
            const scope = active orelse return err;
            if (@as(anyerror, err) == error.OutOfMemory and !scope.capture_allocation) return err;
            scope.failure = err;
            scope.reason = raw.Diagnostics.refusal();
            return error.CapturedWorkspaceRefusal;
        };
    }

    pub fn reraise(failure: raw.Error, reason: ?[]const u8) Failure {
        const scope = active orelse return failure;
        scope.failure = failure;
        scope.reason = reason;
        return error.CapturedWorkspaceRefusal;
    }

    pub fn exchange(scope: ?*Scope) ?*Scope {
        const previous = active;
        active = scope;
        return previous;
    }

    pub fn run(
        self: *Scope,
        comptime f: anytype,
        args: anytype,
    ) @TypeOf(@call(.auto, f, args)) {
        const prior = exchange(self);
        defer _ = exchange(prior);
        self.failure = null;
        self.reason = null;
        const value = @call(.auto, f, args) catch |err| {
            if (@as(anyerror, err) == error.CapturedWorkspaceRefusal) {
                if (self.failure) |failure| return @errorCast(failure);
            }
            self.reason = null;
            return err;
        };
        self.reason = null;
        return value;
    }

    pub fn unrecorded(comptime f: anytype, args: anytype) @TypeOf(@call(.auto, f, args)) {
        const prior = exchange(null);
        defer _ = exchange(prior);
        return @call(.auto, f, args);
    }

    pub fn recording(comptime f: anytype, args: anytype) @TypeOf(@call(.auto, f, args)) {
        if (active != null) return @call(.auto, f, args);
        var scope: Scope = .{};
        return scope.run(f, args);
    }

    pub fn report(err: anyerror) Report {
        if (err == error.CapturedWorkspaceRefusal) {
            if (active) |scope| if (scope.failure) |failure|
                return scope.caught(failure);
        }
        return .{ .failure = err };
    }

    pub fn caught(self: Scope, err: anyerror) Report {
        return .{ .failure = err, .reason = self.reason };
    }

    pub fn code(err: anyerror) anyerror {
        return report(err).failure;
    }
};

pub const Failure = raw.Error || error{CapturedWorkspaceRefusal};

pub fn Metered(comptime T: type) type {
    return struct { result: Failure!T, remaining: ?u64, work: u64 };
}

pub const CapsuleReceipt = raw.CapsuleReceipt;
pub const Checkpoint = raw.Checkpoint;
pub const ProducingRoot = raw.ProducingRoot;
pub const RootedCheckpoint = raw.RootedCheckpoint;
pub const packaged_root = raw.packaged_root;
pub const ExperimentPump = raw.ExperimentPump;
pub const stored_producer: ProducingRoot = packaged_root;

pub fn ownProducer(
    producer: ProducingRoot,
    expected: ProducingRoot,
) error{UnsupportedProducer}!void {
    if (!std.meta.eql(producer, expected)) return error.UnsupportedProducer;
}
pub const Digest = raw.Digest;
pub const Error = raw.Error;
pub const Experiment = raw.Experiment;
pub const ExperimentSegment = raw.ExperimentSegment;
pub const Instrumentation = raw.Instrumentation;
pub const Manifest = raw.Manifest;
pub const Prepared = raw.Prepared;
pub const Publication = raw.Publication;
pub const Evidence = raw.Evidence;
pub const Publish = raw.Publish;
pub const Pump = raw.Pump;
pub const Realization = raw.Realization;
pub const Resident = raw.Resident;
pub const RuntimeArtifact = raw.RuntimeArtifact;
pub const RuntimeObservation = raw.RuntimeObservation;
pub const default_realization = raw.default_realization;

pub const Capsule = struct {
    pub const Binding = raw.Capsule.Binding;
    pub const ClaimError = raw.Capsule.ClaimError;
    pub const Command = raw.Capsule.Command;
    pub const Envelope = raw.Capsule.Envelope;
    pub const Kind = raw.Capsule.Kind;
    pub const OuterView = raw.Capsule.OuterView;
    pub const Provenance = raw.Capsule.Provenance;
    pub const Record = raw.Capsule.Record;
    pub const Reference = raw.Capsule.Reference;
    pub const SwitchDecision = raw.Capsule.SwitchDecision;
    pub const SwitchOwner = raw.Capsule.SwitchOwner;
    pub const Verifier = raw.Capsule.Verifier;
    pub const identity = raw.Capsule.identity;
    pub const outerViewSchema = adapted(raw.Capsule.outerViewSchema);
    pub const read = adapted(raw.Capsule.read);
    pub const readCommand = adapted(raw.Capsule.readCommand);
};

pub const Compiler = struct {
    pub const ExportedSource = raw.Compiler.ExportedSource;
    pub const Lowering = raw.Compiler.Lowering;
    pub const RecordProposal = raw.Compiler.RecordProposal;
    pub const ValidationPolicy = raw.Compiler.ValidationPolicy;
    pub const SourceModule = raw.Compiler.SourceModule;
    pub const SourceReferences = raw.Compiler.SourceReferences;
    pub const checker_identity = raw.Compiler.checker_identity;
    pub const horos_package = raw.Compiler.horos_package;
    pub const compile = adapted(raw.Compiler.compile);
    pub const exportSource = adapted(raw.Compiler.exportSource);
    pub const exportSourceWithChecks = adapted(raw.Compiler.exportSourceWithChecks);
    pub const sourceReferences = adapted(raw.Compiler.sourceReferences);
};

pub const Diagnostics = struct {
    pub const Census = raw.Diagnostics.Census;
    pub const Physical = raw.Diagnostics.Physical;
    pub const Realization = raw.Diagnostics.Realization;
    pub const Statistics = raw.Diagnostics.Statistics;
    pub const refusal = raw.Diagnostics.refusal;
    pub const census = adapted(raw.Diagnostics.census);
    pub const derive = adapted(raw.Diagnostics.derive);
    pub const deriveBase = adapted(raw.Diagnostics.deriveBase);
    pub const observeStatistics = adapted(raw.Diagnostics.observeStatistics);
    pub const physical = adapted(raw.Diagnostics.physical);
    pub const prepare = adapted(raw.Diagnostics.prepare);
    pub const realization = adapted(raw.Diagnostics.realization);
    pub const statistics = adapted(raw.Diagnostics.statistics);

    pub const Certification = struct {
        const Raw = raw.Diagnostics.Certification;
        pub const Key = Raw.Key;
        pub const Pair = Raw.Pair;
        pub const Verdict = Raw.Verdict;
        pub const Replayed = Raw.Replayed;
        pub const Measured = Raw.Measured;
        pub const Measurement = Raw.Measurement;
        pub const Binding = Raw.Binding;
        pub const Position = Raw.Position;
        pub const End = Raw.End;
        pub const Description = Raw.Description;
        pub const Executor = Raw.Executor;
        pub const Fences = Raw.Fences;
        pub const attach = adapted(Raw.attach);
        pub const detach = adapted(Raw.detach);
        pub const follow = adapted(Raw.follow);
        pub const arm = adapted(Raw.arm);
        pub const takeRecord = adapted(Raw.takeRecord);
        pub const adopt = adapted(Raw.adopt);
        pub const executing = adapted(Raw.executing);
        pub const planned = adapted(Raw.planned);
        pub const replay = adapted(Raw.replay);
        pub const createHost = adapted(Raw.createHost);
        pub const openReplay = adapted(Raw.openReplay);
        pub const restoreReplay = adapted(Raw.restoreReplay);
        pub const advanceReplay = adapted(Raw.advanceReplay);
        pub const replayPosition = adapted(Raw.replayPosition);
        pub const saveReplay = adapted(Raw.saveReplay);
        pub const describePrepared = adapted(Raw.describePrepared);
        pub const describeResident = adapted(Raw.describeResident);
        pub const fence = adapted(Raw.fence);
        pub const importFence = adapted(Raw.importFence);
        pub const fenced = adapted(Raw.fenced);

        pub fn attached(host: *Host) bool {
            return Raw.attached(host.package());
        }
    };
};

pub const Views = struct {
    pub const Disclosure = raw.Views.Disclosure;
    pub const ValueAccess = raw.Views.ValueAccess;
    pub const FieldSelection = raw.Views.FieldSelection;
    pub const BlobRange = raw.Views.BlobRange;
    pub const Binding = raw.Views.Binding;
    pub const Node = raw.Views.Node;
    pub const Root = raw.Views.Root;
    pub const Edge = raw.Views.Edge;
    pub const TypedValue = raw.Views.TypedValue;
    pub const Structure = raw.Views.Structure;
    pub const Schema = raw.Views.Schema;
    pub const BlobSlice = raw.Views.BlobSlice;
    pub const Coverage = raw.Views.Coverage;
    pub const GuestView = raw.Views.GuestView;
    pub const DetailedView = raw.Views.DetailedView;
    pub const Snapshot = raw.Views.Snapshot;
    pub const Scope = raw.Views.Scope;
    pub const detailedSchema = adapted(raw.Views.detailedSchema);
    pub const schema = adapted(raw.Views.schema);
};

pub const Analysis = struct {
    pub const InterpretationInput = raw.Analysis.InterpretationInput;
    pub const InterpretationOutput = raw.Analysis.InterpretationOutput;
    pub const interpretation = adapted(raw.Analysis.interpretation);
};

pub const PackageHost = raw.Host;
pub const Checks = raw.Checks;

pub fn recordingHost(host: *PackageHost) *Host {
    return @ptrCast(host);
}

pub const Approval = struct {
    roots: [1]Digest = undefined,
    count: u1 = 0,
    producer: ProducingRoot = stored_producer,

    pub fn policy(self: *const Approval) Compiler.ValidationPolicy {
        return .{ .approved_roots = self.roots[0..self.count] };
    }
};

pub const Host = opaque {
    pub fn package(self: *Host) *PackageHost {
        return @ptrCast(self);
    }

    pub fn approval(self: *Host, runtime: RuntimeArtifact, scratch: std.mem.Allocator) !Approval {
        const manifest = try self.runtimeManifest(runtime, scratch);
        defer scratch.free(manifest.text);
        if (manifest.lineage != null or !std.mem.eql(u8, manifest.policy, "kosmos.source-root/1"))
            return .{};
        const encoded = try self.encodeRuntime(runtime, scratch);
        defer scratch.free(encoded);
        return .{
            .roots = .{try self.approvedRootIdentity(runtime)},
            .count = 1,
            .producer = .{ .authored = .{
                .identity = try self.artifactIdentity(runtime),
                .bytes = encoded.len,
                .source = manifest.source,
            } },
        };
    }

    pub const Capacities = raw.Host.Capacities;
    pub const create = adapted(raw.Host.create);
    pub const createWithChecks = adapted(raw.Host.createWithChecks);
    pub const destroy = adapted(raw.Host.destroy);
    pub const admitRuntime = adapted(raw.Host.admitRuntime);
    pub const copyRuntime = adapted(raw.Host.copyRuntime);
    pub const releaseRuntime = adapted(raw.Host.releaseRuntime);
    pub const artifactIdentity = adapted(raw.Host.artifactIdentity);
    pub const approvedRootIdentity = adapted(raw.Host.approvedRootIdentity);
    pub const encodeRuntime = adapted(raw.Host.encodeRuntime);
    pub const runtimeManifest = adapted(raw.Host.runtimeManifest);
    pub const runtimeImage = adapted(raw.Host.runtimeImage);
    pub const validateRuntime = adapted(raw.Host.validateRuntime);
    pub const validateRuntimeAgainst = adapted(raw.Host.validateRuntimeAgainst);
    pub const deriveRecord = adapted(raw.Host.deriveRecord);
    pub const prepare = adapted(raw.Host.prepare);
    pub const prepareWithRuntime = adapted(raw.Host.prepareWithRuntime);
    pub const derive = adapted(raw.Host.derive);
    pub const releasePrepared = adapted(raw.Host.releasePrepared);
    pub const hooksEnabled = adapted(raw.Host.hooksEnabled);
    pub const retainRuntime = adapted(raw.Host.retainRuntime);
    pub const inspect = adapted(raw.Host.inspect);
    pub const inspectDetailed = adapted(raw.Host.inspectDetailed);
    pub const inspectOuter = adapted(raw.Host.inspectOuter);
    pub const start = adapted(raw.Host.start);
    pub const restore = adapted(raw.Host.restore);
    pub const restoreCapsule = adapted(raw.Host.restoreCapsule);
    pub const publish = adapted(raw.Host.publish);
    pub const beginAdvance = adapted(raw.Host.beginAdvance);
    pub const pump = adapted(raw.Host.pump);
    pub const checkpoint = adapted(raw.Host.checkpoint);
    pub const residentRealization = adapted(raw.Host.residentRealization);
    pub const residentRuntime = adapted(raw.Host.residentRuntime);
    pub const runtimeBinding = adapted(raw.Host.runtimeBinding);
    pub const runtimeObservation = adapted(raw.Host.runtimeObservation);
    pub const publishCapsule = adapted(raw.Host.publishCapsule);
    pub const realize = adapted(raw.Host.realize);
    pub const resolveRealization = adapted(raw.Host.resolveRealization);
    pub const takeCheckpoint = adapted(raw.Host.takeCheckpoint);
    pub const transferCheckpoint = adapted(raw.Host.transferCheckpoint);
    pub const transferCapsule = adapted(raw.Host.transferCapsule);
    pub const close = adapted(raw.Host.close);
    pub const releaseResident = adapted(raw.Host.releaseResident);
    pub const discardResident = adapted(raw.Host.discardResident);
    pub const startExperiment = adapted(raw.Host.startExperiment);
    pub const restoreExperiment = adapted(raw.Host.restoreExperiment);
    pub const beginExperiment = adapted(raw.Host.beginExperiment);
    pub const pumpExperiment = adapted(raw.Host.pumpExperiment);
    pub const experimentSegment = adapted(raw.Host.experimentSegment);
    pub const checkpointExperiment = adapted(raw.Host.checkpointExperiment);
    pub const experimentStatus = adapted(raw.Host.experimentStatus);
    pub const releaseExperiment = adapted(raw.Host.releaseExperiment);
};

pub const Programs = raw.Programs;

fn native(comptime T: type) type {
    return if (T == *raw.Host) *Host else T;
}

fn adapted(comptime operation: anytype) @TypeOf(Adapter(operation).function) {
    return Adapter(operation).function;
}

fn Adapter(comptime operation: anytype) type {
    const signature = @typeInfo(@TypeOf(operation)).@"fn";
    const Returned = signature.return_type.?;
    const metered = @typeInfo(Returned) == .@"struct";
    const Outcome = if (metered) @FieldType(Returned, "result") else Returned;
    const Payload = @typeInfo(Outcome).error_union.payload;
    const Errors = @typeInfo(Scope.Tracked(Outcome)).error_union.error_set;
    const Result = if (metered) Metered(Payload) else Errors!native(Payload);
    return struct {
        fn Arg(comptime i: usize) type {
            return native(signature.param_types[i].?);
        }

        fn invoke(args: anytype) Result {
            var inputs: std.meta.ArgsTuple(@TypeOf(operation)) = undefined;
            inline for (args, 0..) |value, i| {
                inputs[i] = if (@TypeOf(value) == *Host) @ptrCast(value) else value;
            }
            if (comptime metered) {
                const value = @call(.auto, operation, inputs);
                return .{
                    .result = Scope.track(value.result),
                    .remaining = value.remaining,
                    .work = value.work,
                };
            }
            const value = try Scope.track(@call(.auto, operation, inputs));
            return if (Payload == *raw.Host) @ptrCast(value) else value;
        }

        const function = switch (signature.param_types.len) {
            1 => one,
            2 => two,
            3 => three,
            4 => four,
            5 => five,
            6 => six,
            7 => seven,
            8 => eight,
            else => @compileError("unsupported Kosmos call arity"),
        };
        fn one(a: Arg(0)) Result {
            return invoke(.{a});
        }
        fn two(a: Arg(0), b: Arg(1)) Result {
            return invoke(.{ a, b });
        }
        fn three(a: Arg(0), b: Arg(1), c: Arg(2)) Result {
            return invoke(.{ a, b, c });
        }
        fn four(a: Arg(0), b: Arg(1), c: Arg(2), d: Arg(3)) Result {
            return invoke(.{ a, b, c, d });
        }
        fn five(a: Arg(0), b: Arg(1), c: Arg(2), d: Arg(3), e: Arg(4)) Result {
            return invoke(.{ a, b, c, d, e });
        }
        fn six(a: Arg(0), b: Arg(1), c: Arg(2), d: Arg(3), e: Arg(4), f: Arg(5)) Result {
            return invoke(.{ a, b, c, d, e, f });
        }
        fn seven(
            a: Arg(0),
            b: Arg(1),
            c: Arg(2),
            d: Arg(3),
            e: Arg(4),
            f: Arg(5),
            g: Arg(6),
        ) Result {
            return invoke(.{ a, b, c, d, e, f, g });
        }
        fn eight(
            a: Arg(0),
            b: Arg(1),
            c: Arg(2),
            d: Arg(3),
            e: Arg(4),
            f: Arg(5),
            g: Arg(6),
            h: Arg(7),
        ) Result {
            return invoke(.{ a, b, c, d, e, f, g, h });
        }
    };
}
