//! One stdin reader and stdout writer; protocol admission grants no effects.
const std = @import("std");
const kosmos = @import("kosmos");
const json = @import("json.zig");
const protocol = @import("protocol.zig");
const registry = @import("registry.zig");
const discovery = @import("discovery.zig");
const client_api = @import("client.zig");
const tasks = @import("tasks.zig");
const evaluator = @import("protean_evaluator");
const Namespace = @import("namespace.zig").Namespace;
const transport_api = @import("transport.zig");
const Session = @import("session.zig").Session;
const c = @import("native_c");
const identity = @import("identity.zig");
const certification = @import("certification.zig");
const promotion = @import("promotion.zig");
pub const testing_promotion = if (@import("builtin").is_test) promotion else void;
const Shutdown = enum { park, cancel };
/// One bounded, nonblocking fatal diagnostic. Error names contain no request,
/// profile, credential, path or provider payload data.
pub fn reportFailure(err: anyerror) u8 {
    const flags = c.fcntl(c.STDERR_FILENO, c.F_GETFL);
    if (flags < 0 or c.fcntl(c.STDERR_FILENO, c.F_SETFL, flags | c.O_NONBLOCK) < 0) return 74;
    defer _ = c.fcntl(c.STDERR_FILENO, c.F_SETFL, flags);
    var buffer: [192]u8 = undefined;
    const message = switch (err) {
        error.UnsupportedStateFormat => "protean: unsupported state format; " ++
            "use a fresh state directory for this release\n",
        error.MissingNamespace => "protean: --state-dir names no namespace; " ++
            "promote export reads an existing deployment's state directory\n",
        error.MissingCredentialSource => "protean: select --credential-file FILE " ++
            "or --chatgpt-account LABEL\n",
        error.ConflictingCredentialSources => "protean: --credential-file and " ++
            "--chatgpt-account are mutually exclusive\n",
        error.MissingChatGPTSelection => "protean: --siwc-bin requires " ++
            "--chatgpt-account LABEL for a new live task\n",
        error.SiwcExecutableUnavailable,
        error.UnsupportedSiwcVersion,
        => "protean: install siwc; " ++
            "brew install tkersey/tap/siwc; " ++
            "or select --siwc-bin ABSOLUTE_PATH\n",
        error.SiwcCommandFailed,
        error.SiwcProcessUnavailable,
        error.SiwcTimeout,
        error.SiwcOutputLimit,
        error.InvalidSiwcProtocol,
        => "protean: siwc credentials are unavailable; inspect " ++
            "siwc status --app protean --account LABEL --json " ++
            "and repair the selected registration\n",
        error.ChatGPTRegistrationRequired => "protean: sign in with " ++
            "siwc login --app protean --account LABEL; " ++
            "use --new-account LABEL only for a new registration\n",
        error.UnsupportedChatGPTCapability => "protean: ChatGPT requires " ++
            "null max_output_tokens, standard/auto reasoning, " ++
            "additional_tools, and no explicit cache, cache diagnostics, or effort updates\n",
        error.CredentialBindingMismatch => "protean: credentials do not match " ++
            "this task's frozen billing identity\n",
        error.ProtectedAuthenticationInput => "protean: model input is inside a " ++
            "protected authentication directory\n",
        error.HardLinkedModelInput => "protean: model input files must have one hard link; " ++
            "copy the selected file to a distinct regular file\n",
        else => std.fmt.bufPrint(&buffer, "protean: {s}\n", .{@errorName(err)}) catch return 74,
    };
    _ = c.write(c.STDERR_FILENO, message.ptr, message.len);
    return 74;
}
pub fn Connection(comptime Types: type) type {
    return struct {
        application: *const discovery.Application,
        instance: []const u8,
        artifact_identity: [32]u8,
        initialized: bool = false,
        closing: bool = false,
        shutdown: ?Shutdown = null,
        recovery_offset: usize = 0,
        limits: protocol.Limits = .{},
        client: ?*client_api.Client(Types) = null,
        status: ?evaluator.Status = null,
        launch_profile: ?discovery.LaunchProfile = null,
        pub fn call(self: *@This(), a: std.mem.Allocator, request: protocol.Call) !json.Value {
            const admits = self.initialized and self.shutdown == null and
                client_api.acknowledgesAdmission(request.method);
            if (!admits) if (self.client) |client| {
                if (self.initialized and client.service.namespace.store.fenced) {
                    if (try self.control(a, request)) |result| return result;
                }
                client.service.namespace.barrier() catch |err| {
                    const kind = failureKind(err);
                    return protocol.failure(a, request.id, kind, failureRecovery(kind));
                };
            };
            if (request.method == .initialize) return self.initialize(a, request);
            if (!self.initialized) return protocol.failure(
                a,
                request.id,
                .ProtocolState,
                "correct_request",
            );
            std.debug.assert(self.initialized);
            if (self.shutdown != null and
                (request.method == .@"task.submit" or
                    request.method == .@"task.message" or
                    request.method == .@"task.resume" or
                    request.method == .@"task.respond" or
                    request.method == .@"task.reconcile" or
                    request.method == .@"task.adopt" or
                    request.method == .@"task.dispose" or
                    request.method == .placement))
                return protocol.failure(
                    a,
                    request.id,
                    .StateConflict,
                    failureRecovery(.StateConflict),
                );
            if (try self.control(a, request)) |result| return result;
            const client = self.client orelse return protocol.failure(
                a,
                request.id,
                .UnsupportedCapability,
                "correct_request",
            );
            std.debug.assert(self.initialized and self.client != null);
            const result = client.call(a, request.method, request.params) catch |err| {
                return self.clientFailure(a, request, client, err);
            };
            return protocol.response(a, request.id, result);
        }
        fn requestShutdown(
            self: *@This(),
            a: std.mem.Allocator,
            request: protocol.Call,
        ) !json.Value {
            const text = json.text(
                request.params.object.get("mode").?,
            ) catch return protocol.failure(
                a,
                request.id,
                .InvalidParams,
                "correct_request",
            );
            const mode = std.meta.stringToEnum(
                Shutdown,
                text,
            ) orelse return protocol.failure(
                a,
                request.id,
                .InvalidParams,
                "correct_request",
            );
            if (self.shutdown != null and self.shutdown.? != mode) return protocol.failure(
                a,
                request.id,
                .StateConflict,
                failureRecovery(.StateConflict),
            );
            self.shutdown = mode;
            std.debug.assert(self.shutdown.? == mode);
            var result = json.object();
            try json.put(a, &result, "mode", json.string(@tagName(mode)));
            try json.put(a, &result, "accepted", .{ .bool = true });
            return protocol.response(a, request.id, result);
        }
        fn ping(self: *@This(), a: std.mem.Allocator, request: protocol.Call) !json.Value {
            var result = json.object();
            try json.put(a, &result, "server_instance_id", json.string(self.instance));
            if (self.client) |client| {
                const service = client.service;
                try json.put(a, &result, "degraded_durability", .{
                    .bool = service.namespace.degradedDurability(),
                });
                if (!service.namespace.store.fenced) {
                    if (service.certifier) |owner| {
                        const report = certificationReport(a, owner) catch |err|
                            return protocol.failure(
                                a,
                                request.id,
                                failureKind(err),
                                failureRecovery(failureKind(err)),
                            );
                        try json.put(a, &result, "certification", report);
                    }
                    try json.put(a, &result, "scheduling", try schedulingReport(a, service));
                }
            }
            try json.put(a, &result, "realization_fallbacks", try self.realizationFallbacks(a));
            return protocol.response(a, request.id, result);
        }
        fn realizationFallbacks(self: *@This(), a: std.mem.Allocator) !json.Value {
            const status = self.status orelse return .null;
            return json.string(try std.fmt.allocPrint(a, "{d}", .{status.fallbacks.*}));
        }
        fn describe(self: *@This(), a: std.mem.Allocator, request: protocol.Call) !json.Value {
            const launch = if (self.client) |client|
                if (!client.service.profile.authority.revoked and
                    client.service.profile.authority.disclosure) self.launch_profile else null
            else
                null;
            const result = self.application.describe(
                a,
                request.params,
                launch,
            ) catch |err| return protocol.failure(
                a,
                request.id,
                failureKind(err),
                failureRecovery(failureKind(err)),
            );
            return protocol.response(a, request.id, result);
        }
        fn control(self: *@This(), a: std.mem.Allocator, request: protocol.Call) !?json.Value {
            switch (request.method) {
                .shutdown => return try self.requestShutdown(a, request),
                .ping => return try self.ping(a, request),
                .describe => return try self.describe(a, request),
                .@"artifact.read" => if (self.client == null and json.get(
                    request.params,
                    "task_id",
                ) == null) {
                    // Discovery-only launch authorizes only the same immutable
                    // public schemas as describe, never task/private artifacts.
                    const result = self.application.readSchemaArtifact(
                        a,
                        request.params,
                    ) catch |err| return try protocol.failure(
                        a,
                        request.id,
                        failureKind(err),
                        failureRecovery(failureKind(err)),
                    );
                    return try protocol.response(a, request.id, result);
                },
                else => {},
            }
            return null;
        }
        fn clientFailure(
            _: *@This(),
            a: std.mem.Allocator,
            request: protocol.Call,
            client: *client_api.Client(Types),
            err: anyerror,
        ) !json.Value {
            const kind = failureKind(err);
            if (kind == .PublicationRefused) {
                const record = client.refusal();
                const recovery = client.refusalHint();
                var failure = try protocol.failure(a, request.id, kind, recovery);
                const details = failure.object.getPtr("error").?.object.getPtr("data").?;
                try json.put(a, details, "refusal", try client_api.refusalJson(a, record));
                return failure;
            }
            if (kind == .CursorExpired) {
                const range = client.cursorRange(
                    a,
                    request.params,
                ) catch |range_error| return protocol.failure(
                    a,
                    request.id,
                    failureKind(range_error),
                    failureRecovery(failureKind(range_error)),
                );
                var failure = try protocol.failure(
                    a,
                    request.id,
                    kind,
                    "read_status_or_result",
                );
                const details = failure.object.getPtr("error").?.object.getPtr("data").?;
                try json.put(
                    a,
                    details,
                    "earliest_available_seq",
                    json.string(try std.fmt.allocPrint(a, "{d}", .{range.first})),
                );
                try json.put(
                    a,
                    details,
                    "high_water_seq",
                    json.string(try std.fmt.allocPrint(a, "{d}", .{range.last})),
                );
                return failure;
            }
            var failure = try protocol.failure(a, request.id, kind, failureRecovery(kind));
            if (request.method == .placement) {
                const marker = switch (err) {
                    error.PreparationPending => "preparation_pending",
                    error.WorkRetryPending => "work_retry_pending",
                    else => return failure,
                };
                const details = failure.object.getPtr("error").?.object.getPtr("data").?;
                try json.put(a, details, marker, .{ .bool = true });
            }
            return failure;
        }
        fn initialize(self: *@This(), a: std.mem.Allocator, request: protocol.Call) !json.Value {
            if (self.initialized) return protocol.failure(
                a,
                request.id,
                .ProtocolState,
                "correct_request",
            );
            const versions = request.params.object.get("protocol_versions").?;
            const accepted = protocol.accepts(versions) catch return protocol.failure(
                a,
                request.id,
                .InvalidParams,
                "correct_request",
            );
            if (json.get(request.params, "client_info")) |info| {
                protocol.closed(info, .{ .required = &.{ "name", "version" } }) catch
                    return protocol.failure(a, request.id, .InvalidParams, "correct_request");
                for (info.object.values()) |value| if (value != .string or value.string.len > 128)
                    return protocol.failure(a, request.id, .InvalidParams, "correct_request");
            }
            if (!accepted) {
                self.closing = true;
                std.debug.assert(self.closing and !self.initialized);
                var fault = try protocol.failure(a, request.id, .ProtocolState, "correct_request");
                var versions_out: std.array_list.Managed(json.Value) = .init(a);
                try versions_out.append(json.string(protocol.version));
                const error_value = fault.object.getPtr("error").?;
                try json.put(a, error_value.object.getPtr(
                    "data",
                ).?, "supported_versions", .{ .array = versions_out });
                return fault;
            }
            self.initialized = true;
            std.debug.assert(self.initialized and !self.closing);
            var result = json.object();
            try json.put(a, &result, "protocol_version", json.string(protocol.version));
            try json.put(a, &result, "server_instance_id", json.string(self.instance));
            var info = json.object();
            try json.put(a, &info, "name", json.string("Protean native host"));
            try json.put(a, &info, "version", json.string(@import("native_options").host_version));
            try json.put(a, &result, "server_info", info);
            try json.put(
                a,
                &result,
                "build_manifest_id",
                json.string(self.application.manifest_id),
            );
            try json.put(
                a,
                &result,
                "native_artifact_sha256",
                json.string(try a.dupe(u8, &std.fmt.bytesToHex(self.artifact_identity, .lower))),
            );
            const limits_bytes = try std.json.Stringify.valueAlloc(a, self.limits, .{});
            const limits = try json.parse(a, limits_bytes, .{});
            try json.put(a, &result, "limits", limits.value);
            try json.put(a, &result, "capabilities", try self.describeCapabilities(a));
            try json.put(a, &result, "kosmos_realization", if (self.status) |status|
                json.string(@tagName(status.realization))
            else
                .null);
            try json.put(a, &result, "realization_fallbacks", try self.realizationFallbacks(a));
            return protocol.response(a, request.id, result);
        }
        fn describeCapabilities(self: *@This(), a: std.mem.Allocator) !json.Value {
            var messages = false;
            if (self.client) |client| for (client.service.handlers.entries) |entry| {
                messages = messages or entry.declaration.kind == .inbox;
            };
            return @import("values.zig").toJson(protocol.Capabilities, a, .{
                .task_events = self.client != null,
                .message_input = messages,
                .task_execution = self.client != null,
                .task_reconciliation = self.client != null,
                .placement = if (self.client) |client|
                    client.service.profile.placement != null
                else
                    false,
                .semantic_construction = if (self.client) |client|
                    client.service.profile.semantic_construction != null
                else
                    false,
            });
        }
        fn member(
            self: *@This(),
            a: std.mem.Allocator,
            value: json.Value,
            batch: bool,
        ) !?json.Value {
            return switch (protocol.admit(value, self.limits, batch)) {
                .notification => null,
                .failure => |fault| try protocol.failure(
                    a,
                    fault.id,
                    fault.kind,
                    "correct_request",
                ),
                .call => |request| try self.call(a, request),
            };
        }
        pub fn reply(self: *@This(), a: std.mem.Allocator, value: json.Value) !?[]u8 {
            const response = try self.frame(a, value) orelse return null;
            return json.frame(a, response) catch |err| {
                if (err != error.Capacity or response != .array) return err;
                return try fitPingBatch(a, value.array.items, self.limits, response);
            };
        }
        fn frame(self: *@This(), a: std.mem.Allocator, value: json.Value) !?json.Value {
            if (self.client) |client| client.batch = value == .array;
            if (value != .array) return self.member(a, value, false);
            protocol.batchPreflight(value.array.items, self.limits) catch |err| {
                if (err == error.DuplicateId) self.closing = true;
                return try protocol.failure(a, .null, .InvalidRequest, "correct_request");
            };
            var results: std.array_list.Managed(json.Value) = .init(a);
            for (value.array.items) |item| if (try self.member(
                a,
                item,
                true,
            )) |result| try results.append(result);
            return if (results.items.len == 0) null else .{ .array = results };
        }
    };
}
const PingSample = struct {
    items: *[]json.Value,
    full: []json.Value,

    fn limit(samples: []const PingSample, count: usize) void {
        for (samples) |sample| sample.items.* = sample.full[0..@min(count, sample.full.len)];
    }
};

fn fitPingBatch(
    a: std.mem.Allocator,
    requests: []const json.Value,
    limits: protocol.Limits,
    response: json.Value,
) ![]u8 {
    var samples: std.ArrayList(PingSample) = .empty;
    defer samples.deinit(a);
    var index: usize = 0;
    for (requests) |request| {
        const admitted = protocol.admit(request, limits, true);
        if (admitted == .notification) continue;
        const reply = response.array.items[index];
        index += 1;
        if (admitted != .call or admitted.call.method != .ping) continue;
        const result = json.get(reply, "result") orelse continue;
        const report = json.get(result, "certification") orelse continue;
        for ([_][]const u8{ "fences", "suspected" }) |name| {
            const items = &report.object.getPtr(name).?.array.items;
            try samples.append(a, .{ .items = items, .full = items.* });
        }
    }
    std.debug.assert(index == response.array.items.len);
    if (samples.items.len == 0) return error.Capacity;

    var low: usize = 0;
    var high: usize = certification.report_limit;
    while (high - low > 1) {
        const mid = low + (high - low) / 2;
        PingSample.limit(samples.items, mid);
        if (try json.fits(a, response, .{})) low = mid else high = mid;
    }
    PingSample.limit(samples.items, low);
    return json.frame(a, response);
}

fn failureRecovery(kind: protocol.Kind) []const u8 {
    // Projection/encoding can fail after an admission has committed. Capacity
    // or internal failure is therefore not proof that a new operation is safe.
    return switch (kind) {
        .StorageUnavailable, .Overloaded, .InternalError => "retry_same_operation_or_inspect",
        .PublicationRefused => "cancel_or_change_premises",
        else => "correct_request",
    };
}
fn failureKind(err: anyerror) protocol.Kind {
    return switch (err) {
        error.Denied, error.UnknownTask, error.NotFound => .NotFound,
        error.OperationConflict => .OperationConflict,
        error.CustodyNotLocal,
        error.CustodyNotRemote,
        error.StaleCustody,
        error.StaleController,
        error.UnsettledRemoteControl,
        => .StateConflict,
        error.Unauthorized,
        error.DisclosureDenied,
        error.ArchiveLimitExceeded,
        error.KeyOwnerMismatch,
        error.SignatureVerificationFailed,
        error.SemanticPolicyDenied,
        error.GuardPolicyDenied,
        => .Denied,
        error.StaleInteraction, error.QuestionMismatch, error.StaleOccurrence => .StaleInteraction,
        error.AnswerConflict => .AnswerConflict,
        error.CursorExpired => .CursorExpired,
        error.Capacity,
        error.OutOfMemory,
        error.Overloaded,
        error.PreparationPending,
        error.WorkRetryPending,
        error.PeerBusy,
        => .Overloaded,
        error.TerminalTask,
        error.InvalidControl,
        error.ObservationBlocked,
        error.StaleRevision,
        error.UnsettledOccurrence,
        error.IncompatibleProfile,
        error.UnsupportedStateFormat,
        error.ShuttingDown,
        error.NonPortable,
        error.NonEmptyNamespace,
        error.ChildCustodyRetained,
        error.AlreadyExists,
        error.ControllerRecoveryUnavailable,
        error.StaleInstructions,
        error.Canceled,
        error.ControllerConversionSchemaMismatch,
        error.ImpureControllerConversion,
        error.ControllerResultSchemaMismatch,
        error.IncompatibleControllerTrial,
        => .StateConflict,
        error.MissingArtifact, error.ArtifactUnavailable => .ArtifactUnavailable,
        error.UnsupportedCapability,
        error.GuardedMobilityUnsupported,
        error.ActiveObserverMobilityUnsupported,
        error.ScheduledObserverMobilityUnsupported,
        => .UnsupportedCapability,
        error.StorageUnavailable, error.CorruptState => .StorageUnavailable,
        error.PublicationRefused => .PublicationRefused,
        error.InvalidParams,
        error.InvalidValue,
        error.InvalidJson,
        error.Overflow,
        error.InvalidCharacter,
        error.InvalidArchive,
        error.UnsafeStatePath,
        => .InvalidParams,
        else => .InternalError,
    };
}
pub fn run(
    comptime Types: type,
    comptime Environment: type,
    comptime Launcher: type,
    init: std.process.Init,
    assets: discovery.Assets,
) !u8 {
    var args = init.minimal.args.iterate();
    _ = args.next();
    const command = args.next() orelse "--help";
    if (std.mem.eql(u8, command, "--help")) {
        if (args.next() != null) return 64;
        try printHelp(Environment, init.io);
        return 0;
    }
    if (std.mem.eql(u8, command, "describe-build") or std.mem.eql(u8, command, "licenses")) {
        if (args.next() != null) return 64;
        try printManifest(Types, Environment, init, assets, Launcher.product_realization);
        return 0;
    }
    var options = LaunchOptions.parse(Environment, command, &args) catch |err| {
        _ = reportFailure(err);
        return 64;
    };
    return runApplication(Types, Environment, Launcher, init, assets, &options);
}
fn runApplication(
    comptime Types: type,
    comptime Environment: type,
    comptime Launcher: type,
    init: std.process.Init,
    assets: discovery.Assets,
    options: *LaunchOptions,
) !u8 {
    // The process allocator supports concurrent workers; each worker owns its
    // arena until join and publication. Actual allocation failure remains visible.
    const a = init.gpa;
    var handlers = try registry.Registry.init(a, &Environment.handlers);
    defer handlers.deinit();
    var application = try discovery.Application.init(Types, a, assets, handlers);
    defer application.deinit();
    const instance = try newInstance(init.io);
    const artifact_identity = try identity.executable(init.io);
    var namespace: ?Namespace = null;
    defer if (namespace) |*owner| owner.close() catch |err| {
        _ = reportFailure(err);
    };
    if (options.state_path) |path|
        namespace = options.openState(a, init.io, path) catch |err| return namespaceCode(err);
    var profile_arena = std.heap.ArenaAllocator.init(a);
    defer profile_arena.deinit();
    const profile_allocator = profile_arena.allocator();
    const initial =
        try offlineProfile(Types, profile_allocator, assets, handlers, artifact_identity.sha256);
    var profile = initial.profile;
    defer if (comptime @hasDecl(Environment, "release")) {
        if (profile.environment) |owner| Environment.release(owner);
    };
    const launched = if (namespace != null)
        try Launcher.launch(a, application.image, options.realization)
    else
        null;
    defer if (launched) |owned| owned.close() catch |err| {
        _ = reportFailure(err);
    };
    if (launched) |owned| profile.roots = owned.roots;
    var service: ?tasks.Service(Types) = null;
    defer if (service) |*owner| owner.close(a) catch |err| {
        _ = reportFailure(err);
    };
    if (namespace) |*owner| service =
        try tasks.Service(Types).init(a, init.io, owner, assets, &application, handlers, profile);
    if (options.promotion_directory) |directory|
        return promoteExport(Types, profile_allocator, &service.?, directory, .stdout()) catch |err|
            promotionCode(err);
    var launch: Launch(Types, Environment) = .{
        .init = init,
        .assets = assets,
        .options = options,
        .a = a,
        .profile_allocator = profile_allocator,
        .profile = &profile,
        .grants = initial.grants,
        .service = &service,
        .status = if (launched) |owned| owned.witness.status() else null,
        .application = &application,
        .instance = &instance,
        .artifact_identity = artifact_identity,
    };
    if (try launch.configure()) |code| return code;
    if (try launch.finalize()) |code| return code;
    return launch.execute();
}
pub fn promoteExport(
    comptime Types: type,
    arena: std.mem.Allocator,
    service: *tasks.Service(Types),
    directory: []const u8,
    out: std.Io.File,
) !u8 {
    var result = try promotion.exportGeneration(
        arena,
        service.certifier.?,
        service.roots.source(),
        directory,
        .none,
    );
    if (service.namespace.degradedDurability()) result.degraded_durability = true;
    const line = try std.json.Stringify.valueAlloc(arena, result, .{
        .emit_null_optional_fields = false,
    });
    try out.writeStreamingAll(service.io, line);
    try out.writeStreamingAll(service.io, "\n");
    return 0;
}
const OfflineProfile = struct { profile: tasks.Profile, grants: []registry.Grant };
fn offlineProfile(
    comptime Types: type,
    profile_allocator: std.mem.Allocator,
    assets: discovery.Assets,
    handlers: registry.Registry,
    runtime_identity: [32]u8,
) !OfflineProfile {
    const grants = try profile_allocator.alloc(registry.Grant, handlers.entries.len);
    for (handlers.entries, grants) |entry, *grant| grant.* = .{
        .identity = entry.declaration.identity,
        .resource_role = entry.declaration.resource_role,
        .resource_identity = @splat(0),
    };
    const profile_bytes = try std.json.Stringify.valueAlloc(profile_allocator, .{
        .mode = "offline",
        .application = Types.application_id,
        .assets = try discovery.digest(profile_allocator, assets.application),
    }, .{});
    const profile: tasks.Profile = .{
        .id = "offline",
        .runtime_identity = runtime_identity,
        .bytes = profile_bytes,
        .authority = .{
            .grants = grants,
            .principal = try std.fmt.allocPrint(profile_allocator, "uid:{d}", .{c.geteuid()}),
            .tenant = "local",
        },
    };
    return .{ .profile = profile, .grants = grants };
}
fn Launch(comptime Types: type, comptime Environment: type) type {
    return struct {
        init: std.process.Init,
        assets: discovery.Assets,
        options: *LaunchOptions,
        a: std.mem.Allocator,
        profile_allocator: std.mem.Allocator,
        profile: *tasks.Profile,
        grants: []registry.Grant,
        service: *?tasks.Service(Types),
        status: ?evaluator.Status,
        application: *discovery.Application,
        instance: []const u8,
        artifact_identity: identity.Identity,
        resource_identity: [32]u8 = undefined,
        fn configure(self: *@This()) !?u8 {
            if (comptime @hasDecl(Environment, "configure")) {
                if (self.options.human != .status and self.options.human != .result) {
                    const frozen = self.frozenInputs() catch return 64;
                    const admitted = Environment.configure(
                        self.profile_allocator,
                        self.init.io,
                        .{
                            .offline = self.options.offline,
                            .scratch_allocator = self.a,
                            .test_provider = self.options.test_provider,
                            .config_path = self.options.config_path,
                            .credential_path = self.options.credential_path,
                            .chatgpt_account = self.options.chatgpt_account,
                            .siwc_bin = self.options.siwc_bin,
                            .siwc_auth_dir = self.options.siwc_auth_dir,
                            .home = self.init.environ_map.get("HOME"),
                            .path = self.init.environ_map.get("PATH"),
                            .validating = self.options.validating,
                            .require_source = self.options.authorize_inference,
                            .trust_root_path = self.options.trust_root_path,
                        },
                        frozen,
                        self.assets,
                    ) catch |err| {
                        _ = reportFailure(err);
                        return 64;
                    };
                    if (frozen == null and !self.options.validating and
                        !self.options.offline and !self.options.test_provider)
                        try self.showBillingSource();
                    if (frozen) |saved| {
                        if (!std.mem.eql(u8, saved.profile, admitted.bytes) or
                            !std.mem.eql(u8, saved.profile_id, admitted.id)) return 64;
                        std.debug.assert(std.mem.eql(u8, saved.profile, admitted.bytes));
                        std.debug.assert(std.mem.eql(u8, saved.profile_id, admitted.id));
                    }
                    self.profile.*.id = admitted.id;
                    self.profile.*.bytes = admitted.bytes;
                    self.profile.*.resources = admitted.resources;
                    self.profile.*.environment = admitted.environment;
                    self.profile.*.semantic_construction = admitted.semantic_construction;
                    self.profile.*.authority.inference = self.options.offline or
                        self.options.authorize_inference;
                    self.profile.*.validate() catch return 64;
                    std.debug.assert(self.profile.*.id.len > 0 and
                        !self.profile.*.authority.revoked);
                    self.application.execution_mode = if (self.options.offline) .offline else .live;
                    if (self.service.*) |*owner| owner.profile = self.profile.*;
                }
            }
            return null;
        }
        fn showBillingSource(self: *@This()) !void {
            const message = if (self.options.chatgpt_account) |account|
                try std.fmt.allocPrint(
                    self.a,
                    "Billing source: ChatGPT plan; account: {s}\n",
                    .{account},
                )
            else
                try self.a.dupe(u8, "Billing source: OpenAI API key\n");
            defer self.a.free(message);
            try std.Io.File.stderr().writeStreamingAll(self.init.io, message);
        }
        fn frozenInputs(self: *@This()) !?tasks.FrozenInputs {
            var frozen: ?tasks.FrozenInputs = null;
            if (self.options.profile_task) |text| {
                const id = try client_api.identifier(16, json.string(text));
                frozen = try self.service.*.?.frozenInputs(self.profile_allocator, id);
            } else if (self.options.human == .@"import-checkpoint") {
                frozen = try self.service.*.?.frozenArchiveInputs(
                    self.profile_allocator,
                    self.options.human_options.checkpoint_input.?,
                );
            } else if (self.options.human != null and self.options.human.? != .run) {
                const id = try selectTask(
                    Types,
                    self.profile_allocator,
                    &self.service.*.?,
                    self.options.human_options.task_id,
                    self.options.human == .@"resume" or self.options.human == .cancel,
                );
                frozen = try self.service.*.?.frozenInputs(self.profile_allocator, id);
            }
            return frozen;
        }
        fn finalize(self: *@This()) !?u8 {
            // Grant the finalized launch profile, including restored immutable inputs.
            // Task admission checks the same digest derived from its durable references.
            self.resource_identity = try self.profile.*.resourceIdentity(
                self.a,
                self.application.image_identity,
            );
            for (self.grants) |*grant| grant.resource_identity = self.resource_identity;
            for (self.grants) |grant| std.debug.assert(std.mem.eql(
                u8,
                &grant.resource_identity,
                &self.resource_identity,
            ));
            if (self.options.placement_path) |path| {
                if (self.service.* == null) return 64;
                self.profile.*.placement = try @import("placement_configuration.zig").load(
                    self.profile_allocator,
                    self.init.io,
                    path,
                );
                self.service.*.?.profile.placement = self.profile.*.placement;
                try self.service.*.?.recoverPlacementFiles(self.a);
            }
            if (self.options.task_text) |text| {
                if (comptime @hasDecl(Environment, "taskInput")) {
                    const input = Environment.taskInput(
                        self.profile_allocator,
                        text,
                    ) catch return 64;
                    self.options.human_options.input_json = try json.canonical(
                        self.profile_allocator,
                        try @import("values.zig").toJson(
                            Types.Input,
                            self.profile_allocator,
                            input,
                        ),
                    );
                } else return 64;
            }
            return null;
        }
        fn execute(self: *@This()) !u8 {
            if (self.options.validating) return self.validateOutput();
            var client: ?client_api.Client(Types) = null;
            if (self.service.*) |*owner| client = .{ .service = owner };
            if (self.options.human) |selected| return humanCommand(
                Types,
                self.a,
                &self.service.*.?,
                &client.?,
                selected,
                self.options.human_options,
                self.instance,
                .stdout(),
            ) catch |err| return self.humanFailure(&client.?, err);
            if (self.options.demo) return self.demo(&self.service.*.?, &client.?);
            var connection: Connection(Types) = .{
                .application = self.application,
                .instance = self.instance,
                .artifact_identity = self.artifact_identity.sha256,
                .client = if (client) |*value| value else null,
                .status = if (client != null) self.status else null,
                // Derive once from the finalized immutable launch inputs, using the
                // same resource identity that issued the capability grants above.
                .launch_profile = if (client != null) .{
                    .id = self.profile.*.id,
                    .sha256 = @import("store.zig").digest(self.profile.*.bytes),
                    .resource_identity = self.resource_identity,
                } else null,
            };
            return serve(Types, self.init.io, self.a, &connection);
        }
        fn validateOutput(self: *@This()) !u8 {
            var result = json.object();
            try json.put(self.profile_allocator, &result, "valid", .{ .bool = true });
            try json.put(
                self.profile_allocator,
                &result,
                "profile_id",
                json.string(self.profile.*.id),
            );
            try json.put(
                self.profile_allocator,
                &result,
                "profile_sha256",
                json.string(try discovery.digest(self.profile_allocator, self.profile.*.bytes)),
            );
            try std.Io.File.stdout().writeStreamingAll(
                self.init.io,
                try json.canonical(self.profile_allocator, result),
            );
            try std.Io.File.stdout().writeStreamingAll(self.init.io, "\n");
            return 0;
        }
        fn humanFailure(self: *@This(), client: *client_api.Client(Types), err: anyerror) !u8 {
            var arena = std.heap.ArenaAllocator.init(self.a);
            defer arena.deinit();
            const frame = arena.allocator();
            const kind = failureKind(err);
            var failure = json.object();
            try json.put(frame, &failure, "error", json.string(@tagName(kind)));
            try json.put(frame, &failure, "reason", json.string(@errorName(err)));
            const recovery = if (kind == .PublicationRefused)
                client.refusalHint()
            else
                failureRecovery(kind);
            try json.put(frame, &failure, "recovery", json.string(recovery));
            if (kind == .PublicationRefused) try json.put(
                frame,
                &failure,
                "refusal",
                try client_api.refusalJson(frame, client.refusal()),
            );
            try std.Io.File.stdout().writeStreamingAll(
                self.init.io,
                try json.canonical(frame, failure),
            );
            try std.Io.File.stdout().writeStreamingAll(self.init.io, "\n");
            return switch (kind) {
                .StorageUnavailable, .InternalError => 74,
                .Overloaded => 75,
                else => 64,
            };
        }
        fn demo(
            self: *@This(),
            demo_service: *tasks.Service(Types),
            demo_client: *client_api.Client(Types),
        ) !u8 {
            var arena = std.heap.ArenaAllocator.init(self.a);
            defer arena.deinit();
            const result = try @import("demo.zig").run(
                Types,
                Environment,
                arena.allocator(),
                demo_service,
                demo_client,
                self.instance,
            );
            try std.Io.File.stdout().writeStreamingAll(
                self.init.io,
                try json.canonical(arena.allocator(), result),
            );
            try std.Io.File.stdout().writeStreamingAll(self.init.io, "\n");
            return 0;
        }
    };
}
const HumanCommand = enum {
    run,
    status,
    result,
    @"resume",
    cancel,
    respond,
    @"export-checkpoint",
    @"import-checkpoint",
};
const AnswerOptions = struct {
    value: ?[]const u8 = null,
    id: ?[]const u8 = null,
    revision: ?[]const u8 = null,
    request: ?[]const u8 = null,
};
const HumanOptions = struct {
    task_id: ?[]const u8 = null,
    input_json: ?[]const u8 = null,
    operation_id: ?[]const u8 = null,
    expected_revision: ?[]const u8 = null,
    answer: AnswerOptions = .{},
    checkpoint_input: ?[]const u8 = null,
    checkpoint_output: ?[]const u8 = null,
};
fn selectTask(
    comptime Types: type,
    a: std.mem.Allocator,
    service: *tasks.Service(Types),
    text: ?[]const u8,
    nonterminal: bool,
) ![16]u8 {
    if (text) |value| return client_api.identifier(16, json.string(value));
    const ids = try service.namespace.store.taskIds(a, nonterminal);
    defer a.free(ids);
    var selected: ?[16]u8 = null;
    for (ids) |candidate| {
        var task = service.task(a, candidate) catch |err| switch (err) {
            error.Denied => continue,
            else => return err,
        };
        task.deinit();
        if (selected != null) return error.AmbiguousTask;
        selected = candidate;
    }
    return selected orelse error.UnknownTask;
}
/// CLI selection and rendering only. All admissions and execution use the same
/// client mapping, task owner and isolated I/O slot as the protocol front end.
pub fn humanCommand(
    comptime Types: type,
    a: std.mem.Allocator,
    service: *tasks.Service(Types),
    client: *client_api.Client(Types),
    command: HumanCommand,
    options: HumanOptions,
    fallback_operation_id: []const u8,
    out: std.Io.File,
) !u8 {
    const operation_id = options.operation_id orelse fallback_operation_id;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const frame = arena.allocator();
    var params = json.object();
    try json.put(frame, &params, "client_operation_id", json.string(operation_id));
    var operation: HumanOperation(Types) = .{
        .frame = frame,
        .service = service,
        .client = client,
        .options = options,
        .params = &params,
        .operation_id = operation_id,
        .out = out,
    };
    var id: [16]u8 = undefined;
    var imported: ?tasks.Admission = null;
    if (command == .@"import-checkpoint") {
        imported = try service.importCheckpoint(frame, operation_id, options.checkpoint_input.?);
        id = imported.?.receipt.task;
        std.debug.assert(imported != null);
    } else if (command == .run) {
        id = try operation.submit();
    } else {
        id = selectTask(
            Types,
            frame,
            service,
            options.task_id,
            command == .@"resume" or command == .cancel,
        ) catch return 64;
        try json.put(
            frame,
            &params,
            "task_id",
            json.string(try frame.dupe(u8, &std.fmt.bytesToHex(id, .lower))),
        );
        if (command == .@"export-checkpoint") return operation.exportCheckpoint(id);
        try operation.update(command, id);
    }
    return operation.finish(a, command, id, imported);
}
fn HumanOperation(comptime Types: type) type {
    return struct {
        frame: std.mem.Allocator,
        service: *tasks.Service(Types),
        client: *client_api.Client(Types),
        options: HumanOptions,
        params: *json.Value,
        operation_id: []const u8,
        out: std.Io.File,
        fn finish(
            self: *@This(),
            a: std.mem.Allocator,
            command: HumanCommand,
            id: [16]u8,
            imported: ?tasks.Admission,
        ) !u8 {
            std.debug.assert((command == .@"import-checkpoint") == (imported != null));
            if (imported) |admitted| std.debug.assert(std.mem.eql(u8, &admitted.receipt.task, &id));
            const shutdown_incomplete = if (command == .run or
                command == .@"resume" or
                command == .cancel or
                command == .respond) try driveHuman(
                Types,
                a,
                self.service,
                self.operation_id,
            ) else false;
            try json.put(
                self.frame,
                self.params,
                "task_id",
                json.string(try self.frame.dupe(u8, &std.fmt.bytesToHex(id, .lower))),
            );
            const result = if (imported) |admitted| try self.client.admission(
                self.frame,
                admitted,
            ) else try self.client.call(
                self.frame,
                if (command == .status) .@"task.status" else .@"task.result",
                self.params.*,
            );
            try self.out.writeStreamingAll(
                self.service.io,
                try json.canonical(self.frame, result),
            );
            try self.out.writeStreamingAll(self.service.io, "\n");
            if (command != .status and command != .result and command != .@"import-checkpoint") {
                return executionExit(result, shutdown_incomplete);
            }
            return 0;
        }
        fn submit(self: *@This()) ![16]u8 {
            try json.put(
                self.frame,
                self.params,
                "application_id",
                json.string(Types.application_id),
            );
            try json.put(
                self.frame,
                self.params,
                "profile_id",
                json.string(self.service.profile.id),
            );
            var typed_input = json.object();
            try json.put(self.frame, &typed_input, "schema_id", json.string(Types.input_schema_id));
            try json.put(
                self.frame,
                &typed_input,
                "value",
                (try json.parse(
                    self.frame,
                    self.options.input_json.?,
                    .{ .bytes = 256 * 1024 },
                )).value,
            );
            try json.put(self.frame, self.params, "input", typed_input);
            const accepted = try self.client.call(self.frame, .@"task.submit", self.params.*);
            return client_api.identifier(16, accepted.object.get("task_id").?);
        }
        fn exportCheckpoint(self: *@This(), id: [16]u8) !u8 {
            const exported = try self.service.exportCheckpoint(
                self.frame,
                id,
                self.options.checkpoint_output.?,
            );
            var result = json.object();
            if (self.service.namespace.degradedDurability())
                try json.put(self.frame, &result, "degraded_durability", .{ .bool = true });
            try json.put(self.frame, &result, "format", json.string("agent-native-checkpoint/1"));
            try json.put(self.frame, &result, "task_id", self.params.object.get("task_id").?);
            try json.put(
                self.frame,
                &result,
                "sha256",
                json.string(try self.frame.dupe(u8, &std.fmt.bytesToHex(exported.sha256, .lower))),
            );
            try json.put(
                self.frame,
                &result,
                "bytes",
                json.string(try std.fmt.allocPrint(self.frame, "{d}", .{exported.bytes})),
            );
            try self.out.writeStreamingAll(
                self.service.io,
                try json.canonical(self.frame, result),
            );
            try self.out.writeStreamingAll(self.service.io, "\n");
            return 0;
        }
        fn update(self: *@This(), command: HumanCommand, id: [16]u8) !void {
            if (command == .@"resume") {
                var current = try self.service.task(self.frame, id);
                defer current.deinit();
                try json.put(
                    self.frame,
                    self.params,
                    "expected_revision",
                    json.string(
                        self.options.expected_revision orelse try std.fmt.allocPrint(
                            self.frame,
                            "{d}",
                            .{current.value.revision},
                        ),
                    ),
                );
                _ = try self.client.call(self.frame, .@"task.resume", self.params.*);
            } else if (command == .cancel) _ = try self.client.call(
                self.frame,
                .@"task.cancel",
                self.params.*,
            ) else if (command == .respond) {
                try self.respond();
            }
        }
        fn respond(self: *@This()) !void {
            var answer = json.object();
            try json.put(self.frame, &answer, "schema_id", json.string(Types.answer_schema_id));
            try json.put(
                self.frame,
                &answer,
                "value",
                (try json.parse(
                    self.frame,
                    self.options.answer.value.?,
                    .{ .bytes = 256 * 1024 },
                )).value,
            );
            try json.put(self.frame, self.params, "answer", answer);
            try json.put(
                self.frame,
                self.params,
                "question_id",
                json.string(self.options.answer.id.?),
            );
            try json.put(
                self.frame,
                self.params,
                "question_revision",
                json.string(self.options.answer.revision.?),
            );
            try json.put(
                self.frame,
                self.params,
                "request_digest",
                json.string(self.options.answer.request.?),
            );
            _ = try self.client.call(self.frame, .@"task.respond", self.params.*);
        }
    };
}
fn executionExit(result: json.Value, shutdown_incomplete: bool) u8 {
    if (shutdown_incomplete) return 2;
    // Waiting for input can be part of cancellation cleanup. Readiness and
    // cancellation intent, not the presentation status, determine settlement.
    if (result.object.get("cancellation")) |intent| if (intent != .null) {
        if (!result.object.get("ready").?.bool) return 2;
        if (result.object.get("associated_work_disposed")) |disposed| if (!disposed.bool) return 2;
    };
    // A terminal application failure does not imply settled cleanup.
    if (result.object.get("outcome")) |outcome| if (json.get(
        outcome,
        "cleanup_complete",
    )) |complete| if (!complete.bool) return 2;
    const status = result.object.get("status").?.string;
    if (std.mem.eql(u8, status, "failed")) return 1;
    for ([_][]const u8{
        "unknown",
        "blocked",
        "cancelling",
        "parked",
    }) |unfinished| if (std.mem.eql(u8, status, unfinished)) return 2;
    return 0;
}
test "execution exit distinguishes application failure from incomplete cleanup" {
    const cases = .{
        .{ "{\"status\":\"failed\",\"outcome\":{\"cleanup_complete\":false}}", 2 },
        .{ "{\"status\":\"failed\",\"outcome\":{\"cleanup_complete\":true}}", 1 },
        .{ "{\"status\":\"cancelled\",\"outcome\":{\"cleanup_complete\":false}}", 2 },
        .{ "{\"status\":\"cancelled\",\"outcome\":{\"cleanup_complete\":true}}", 0 },
        .{ "{\"status\":\"completed\"}", 0 },
        .{ "{\"status\":\"waiting_input\"}", 0 },
        .{ "{\"status\":\"waiting_input\",\"ready\":false,\"cancellation\":null}", 0 },
        .{ "{\"status\":\"waiting_input\",\"ready\":false,\"cancellation\":\"requested\"}", 2 },
        .{ "{\"status\":\"waiting_input\",\"ready\":false,\"cancellation\":\"\"}", 2 },
        .{
            "{\"status\":\"cancelled\",\"ready\":true,\"cancellation\":\"requested" ++
                "\",\"outcome\":{\"cleanup_complete\":true}}",
            0,
        },
        .{
            "{\"status\":\"cancelled\",\"ready\":true,\"cancellation\":\"requested" ++
                "\",\"associated_work_disposed\":false,\"outcome\":{\"cleanup_complete" ++
                "\":true}}",
            2,
        },
        .{
            "{\"status\":\"cancelled\",\"ready\":true,\"cancellation\":\"requested" ++
                "\",\"associated_work_disposed\":true,\"outcome\":{\"cleanup_complete\"" ++
                ":true}}",
            0,
        },
        .{
            "{\"status\":\"completed\",\"ready\":true,\"cancellation\":null,\"assoc" ++
                "iated_work_disposed\":false}",
            0,
        },
        .{ "{\"status\":\"unknown\"}", 2 },
        .{ "{\"status\":\"blocked\"}", 2 },
        .{ "{\"status\":\"cancelling\"}", 2 },
        .{ "{\"status\":\"parked\"}", 2 },
    };
    inline for (cases) |case| {
        var result = try json.parse(std.testing.allocator, case[0], .{});
        defer result.deinit();
        try std.testing.expectEqual(@as(u8, case[1]), executionExit(result.value, false));
        try std.testing.expectEqual(@as(u8, 2), executionExit(result.value, true));
    }
}
fn driveHuman(
    comptime Types: type,
    a: std.mem.Allocator,
    service: *tasks.Service(Types),
    operation_id: []const u8,
) !bool {
    interrupts.store(0, .release);
    if (c.protean_native_signals_begin(interrupt) != 0) return error.IoUnavailable;
    defer c.protean_native_signals_end();
    var session = try Session(Types).init(service);
    const slot = &session;
    var active_session = true;
    defer if (active_session) {
        slot.stop();
        if (slot.busy()) std.process.exit(2);
        slot.deinit() catch |err| {
            _ = reportFailure(err);
        };
    };
    var shutdown_at: ?i64 = null;
    while (true) { // tiger: event-loop -- drives CLI task until parked or interrupted
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const frame = arena.allocator();
        const signals = interrupts.load(.acquire);
        const time = std.Io.Clock.awake.now(service.io).toMilliseconds();
        if (signals > 1 or (shutdown_at != null and time - shutdown_at.? >= 5000)) {
            slot.stop();
            std.process.exit(2);
        }
        if (signals != 0 and shutdown_at == null) {
            shutdown_at = time;
            const digest = @import("store.zig").digest(operation_id);
            const operation = try std.fmt.allocPrint(frame, "interrupt-{s}", .{
                std.fmt.bytesToHex(digest, .lower),
            });
            try service.cancelOwned(frame, operation, "human requested cancellation");
        }
        _ = try slot.collect(frame, false);
        const step = try slot.advance(frame);
        switch (step) {
            .progressed => {},
            .waiting, .idle => {
                if (!humanCanPark(
                    slot.busy(),
                    step == .idle,
                    service.placementActive(),
                    service.shutdownWaiting(),
                )) {
                    if (step == .idle) try slot.idleWait(.fromMilliseconds(20));
                    continue;
                }
                try slot.park(frame);
                const incomplete = shutdown_at != null and try service.shutdownIncomplete(frame);
                try awaitReplays(Types, slot, shutdown_at orelse time);
                active_session = false;
                try slot.deinit();
                return incomplete;
            },
        }
    }
}
fn awaitReplays(comptime Types: type, slot: *Session(Types), started: i64) !void {
    while (slot.verifying()) {
        _ = try slot.service.collectVerifications();
        if (!slot.verifying()) return;
        const time = std.Io.Clock.awake.now(slot.service.io).toMilliseconds();
        if (interrupts.load(.acquire) > 1 or time - started >= 5000) return slot.stop();
        slot.mailbox.drain();
        try slot.waitReplays(.fromMilliseconds(20));
    }
}
var interrupts: std.atomic.Value(u32) = .init(0);
fn interrupt(_: c_int) callconv(.c) void {
    _ = interrupts.fetchAdd(1, .monotonic);
}
fn requestIds(value: json.Value, buffer: *[16]transport_api.Id) []const transport_api.Id {
    var count: usize = 0;
    if (value == .array) {
        if (value.array.items.len > 16) return &.{};
        for (value.array.items) |item| if (json.get(item, "id")) |id| {
            buffer[count] = transport_api.Id.from(id) catch continue;
            count += 1;
        };
    } else if (json.get(value, "id")) |id| {
        buffer[0] = transport_api.Id.from(id) catch return &.{};
        count = 1;
    }
    return buffer[0..count];
}
/// Parking freezes owned membership before disclosure. Emit bounded recovery
/// pages, ending with exactly one server.closed frame. Advance only after the
/// writer owns the page; backpressure leaves the next ID and closure pending.
fn queueClosed(
    comptime Types: type,
    frame: std.mem.Allocator,
    connection: *Connection(Types),
    transport: *transport_api.Transport,
    mode: Shutdown,
    code: u8,
) !bool {
    if (!transport.canAdmit()) return false;
    const owned: []const [16]u8 = if (connection.client) |client|
        client.service.owned.items
    else
        &.{};
    std.debug.assert(connection.recovery_offset <= owned.len);
    // Each fixed-width ID occupies 35 bytes including its separator. The fixed
    // envelope (including LF) fits 256 bytes for every mode/disposition. The
    // page cap also keeps structural tokens below the JSON frame profile.
    const page_limit = @min(
        connection.limits.recovery_task_page,
        (transport.limits.frame_bytes -| 256) / 35,
    );
    const remaining = owned.len - connection.recovery_offset;
    if (remaining != 0 and page_limit == 0) return error.Capacity;
    const end = connection.recovery_offset + @min(remaining, page_limit);
    const complete = end == owned.len;
    var params = json.object();
    try json.put(frame, &params, "mode", json.string(@tagName(mode)));
    try json.put(
        frame,
        &params,
        "disposition",
        json.string(
            if (code == 2) "incomplete" else if (mode == .cancel) "cancelled" else "parked",
        ),
    );
    var pending: std.array_list.Managed(json.Value) = .init(frame);
    for (owned[connection.recovery_offset..end]) |id| {
        try pending.append(json.string(try frame.dupe(u8, &std.fmt.bytesToHex(id, .lower))));
    }
    try json.put(frame, &params, "recovery_tasks", .{ .array = pending });
    try transport.enqueue(
        try json.frame(
            frame,
            try protocol.notification(
                frame,
                if (complete) "server.closed" else "server.recovery",
                params,
            ),
        ),
        &.{},
        connection.client != null,
    );
    connection.recovery_offset = end;
    std.debug.assert(connection.recovery_offset <= owned.len);
    std.debug.assert(complete == (connection.recovery_offset == owned.len));
    return complete;
}
/// Task settlement and complete protocol delivery are separate exit obligations.
fn shutdownDisposition(code: u8, settled: bool, delivery_pending: bool) u8 {
    if (code != 0 and code != 2) return code;
    if (delivery_pending) return 74;
    return if (code == 0 and !settled) 2 else code;
}
fn shutdownCanPark(
    mode: Shutdown,
    pump_failed: bool,
    pump_idle: bool,
    placement_active: bool,
    shutdown_waiting: bool,
) bool {
    return mode == .park or pump_failed or (pump_idle and !placement_active and !shutdown_waiting);
}
fn humanCanPark(
    worker_live: bool,
    pump_idle: bool,
    placement_active: bool,
    shutdown_waiting: bool,
) bool {
    const idle = !worker_live and pump_idle;
    return shutdownCanPark(.cancel, false, idle, placement_active, shutdown_waiting);
}
test "cancel shutdown retains placement activity until quiescence or failure" {
    for ([_]bool{ false, true }) |idle| {
        for ([_]bool{ false, true }) |placement_active| {
            for ([_]bool{ false, true }) |waiting| {
                try std.testing.expectEqual(
                    idle and !placement_active and !waiting,
                    shutdownCanPark(.cancel, false, idle, placement_active, waiting),
                );
                try std.testing.expect(
                    shutdownCanPark(.park, false, idle, placement_active, waiting),
                );
                try std.testing.expect(
                    shutdownCanPark(.cancel, true, idle, placement_active, waiting),
                );
                for ([_]bool{ false, true }) |worker_live| {
                    try std.testing.expectEqual(
                        !worker_live and idle and !placement_active and !waiting,
                        humanCanPark(worker_live, idle, placement_active, waiting),
                    );
                }
            }
        }
    }
}
test "shutdown deadline preserves task and delivery failure distinctions" {
    for ([_]bool{ false, true }) |settled| {
        try std.testing.expectEqual(74, shutdownDisposition(0, settled, true));
        try std.testing.expectEqual(74, shutdownDisposition(2, settled, true));
        try std.testing.expectEqual(2, shutdownDisposition(2, settled, false));
        for ([_]bool{ false, true }) |pending| {
            try std.testing.expectEqual(64, shutdownDisposition(64, settled, pending));
            try std.testing.expectEqual(74, shutdownDisposition(74, settled, pending));
        }
    }
    try std.testing.expectEqual(0, shutdownDisposition(0, true, false));
    try std.testing.expectEqual(2, shutdownDisposition(0, false, false));
}
test "orderly close preserves every recovery ID through full slot and byte queues" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    // Use the real nonblocking writer, including EAGAIN and subsequent drain.
    // Restore stdout before the test runner reports any result.
    const saved = c.dup(1);
    try std.testing.expect(saved >= 0);
    defer _ = c.close(saved);
    defer _ = c.dup2(saved, 1);
    var pipes: [2]c_int = undefined;
    try std.testing.expectEqual(0, c.pipe(&pipes));
    defer _ = c.close(pipes[0]);
    defer _ = c.close(pipes[1]);
    for (pipes) |fd| try std.testing.expect(c.fcntl(fd, c.F_SETFL, c.O_NONBLOCK) >= 0);
    try std.testing.expectEqual(1, c.dup2(pipes[1], 1));
    for ([_]usize{ 0, 1, 40, 1024, 30_000 }) |task_count| {
        for ([_]bool{ false, true }) |byte_pressure| {
            try closePressureCase(a, io, pipes[0], task_count, byte_pressure);
        }
    }
}
const CloseTestTypes = struct {};
fn closePressureCase(
    a: std.mem.Allocator,
    io: std.Io,
    read_fd: c_int,
    task_count: usize,
    byte_pressure: bool,
) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const frame = arena.allocator();
    const frame_bytes: usize = if (task_count < 30_000) 1024 else (protocol.Limits{}).frame_bytes;
    var transport = try transport_api.Transport.init(a, io, .{
        .frame_bytes = frame_bytes,
        .outbound_bytes = 4 * frame_bytes,
    });
    defer transport.deinit();
    // Closure projects only the stable owned IDs, without touching stored
    // task bodies. Real admission/parking is covered by the task-owner tests.
    var service: tasks.Service(CloseTestTypes) = undefined;
    service.owned = .empty;
    defer service.owned.deinit(a);
    try service.owned.resize(a, task_count);
    for (service.owned.items, 0..) |*id, index| std.mem.writeInt(u128, id, index, .little);
    var client: client_api.Client(CloseTestTypes) = .{ .service = &service };
    var connection: Connection(CloseTestTypes) = .{
        .application = undefined,
        .instance = "test",
        .artifact_identity = @splat(0),
        .client = if (task_count == 0) null else &client,
    };
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(a);
    const count: usize = if (byte_pressure) 4 else 64;
    try queueClosePressure(a, frame, &transport, count, byte_pressure, frame_bytes, &expected);
    try verifyBackpressure(
        a,
        frame,
        read_fd,
        &transport,
        &connection,
        count,
        byte_pressure,
        expected.items.len,
    );
    try recoverClosed(
        a,
        frame,
        read_fd,
        &transport,
        &connection,
        expected.items,
        task_count,
        service.owned.items,
    );
}
fn queueClosePressure(
    a: std.mem.Allocator,
    frame: std.mem.Allocator,
    transport: *transport_api.Transport,
    count: usize,
    byte_pressure: bool,
    frame_bytes: usize,
    expected: *std.ArrayList(u8),
) !void {
    const ids = [_]transport_api.Id{try transport_api.Id.from(json.string("shutdown"))};
    for (0..count) |index| {
        const body = if (index + 1 == count)
            "{\"id\":\"shutdown\",\"result\":{}}"
        else
            "{\"method\":\"task.event\"}";
        const padded = try frame.alloc(
            u8,
            if (byte_pressure) frame_bytes - 1 else body.len,
        );
        @memset(padded, ' ');
        @memcpy(padded[0..body.len], body);
        const bytes = if (byte_pressure) padded else body;
        try transport.enqueue(bytes, if (index + 1 == count) &ids else &.{}, false);
        try expected.appendSlice(a, bytes);
        try expected.append(a, '\n');
    }
}
fn verifyBackpressure(
    a: std.mem.Allocator,
    frame: std.mem.Allocator,
    read_fd: c_int,
    transport: *transport_api.Transport,
    connection: *Connection(CloseTestTypes),
    count: usize,
    byte_pressure: bool,
    expected_length: usize,
) !void {
    var buffer: [4096]u8 = @splat('x');
    try fillPipe(&buffer, buffer.len);
    try fillPipe(&buffer, 1);
    try transport.flush(true);
    try std.testing.expectEqual(count, transport.count);
    for (0..2) |_| try std.testing.expect(
        !try queueClosed(CloseTestTypes, frame, connection, transport, .park, 0),
    );
    try std.testing.expectEqual(count, transport.count);
    try std.testing.expectEqual(expected_length, transport.queued_bytes);
    // The peer resumes within the unchanged deadline. Remove only the
    // pipe filler, then let Transport itself retire queued frames.
    try drainPipe(a, read_fd, &buffer, null);
    try transport.flush(true);
    if (!byte_pressure) {
        // Successful writes reset the stall clock without completing the
        // queue. A hard deadline here is still an I/O failure.
        try std.testing.expect(transport.count > 0 and transport.count < count);
        try std.testing.expect(transport.output_progress != null);
        try std.testing.expectEqual(74, shutdownDisposition(0, true, transport.count != 0));
    }
}
fn recoverClosed(
    a: std.mem.Allocator,
    frame: std.mem.Allocator,
    read_fd: c_int,
    transport: *transport_api.Transport,
    connection: *Connection(CloseTestTypes),
    expected: []const u8,
    task_count: usize,
    owned: []const [16]u8,
) !void {
    var buffer: [4096]u8 = undefined;
    var closed = try queueClosed(CloseTestTypes, frame, connection, transport, .park, 0);
    var received: std.ArrayList(u8) = .empty;
    defer received.deinit(a);
    for (0..4096) |_| {
        try drainPipe(a, read_fd, &buffer, &received);
        if (transport.count == 0 and closed) break;
        try transport.flush(true);
        if (!closed) closed = try queueClosed(
            CloseTestTypes,
            frame,
            connection,
            transport,
            .park,
            0,
        );
    }
    try std.testing.expect(closed);
    try std.testing.expectEqual(0, transport.count);
    try std.testing.expectEqual(0, transport.queued_bytes);
    try std.testing.expectEqual(0, transport.outstanding);
    try std.testing.expectEqual(0, shutdownDisposition(0, true, transport.count != 0));
    try verifyClosed(a, received.items, expected, task_count, owned);
}
fn verifyClosed(
    a: std.mem.Allocator,
    received: []const u8,
    expected: []const u8,
    task_count: usize,
    owned: []const [16]u8,
) !void {
    try std.testing.expect(received.len > expected.len);
    try std.testing.expectEqualSlices(u8, expected, received[0..expected.len]);
    const last = received[expected.len..];
    if (task_count <= 1) try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, last, "\n"),
    );
    var lines = std.mem.tokenizeScalar(u8, last, '\n');
    var recovered: usize = 0;
    var closures: usize = 0;
    while (lines.next()) |line| {
        var notice = try json.parse(a, line, .{});
        defer notice.deinit();
        const final = lines.peek() == null;
        try std.testing.expectEqualStrings(
            if (final) "server.closed" else "server.recovery",
            notice.value.object.get("method").?.string,
        );
        if (final) closures += 1;
        const params = notice.value.object.get("params").?;
        try std.testing.expectEqualStrings("park", params.object.get("mode").?.string);
        try std.testing.expectEqualStrings(
            "parked",
            params.object.get("disposition").?.string,
        );
        if (!final) try std.testing.expect(
            params.object.get("recovery_tasks").?.array.items.len != 0,
        );
        for (params.object.get("recovery_tasks").?.array.items) |id| {
            try std.testing.expect(recovered < task_count);
            try std.testing.expectEqualStrings(
                &std.fmt.bytesToHex(owned[recovered], .lower),
                id.string,
            );
            recovered += 1;
        }
    }
    try std.testing.expectEqual(task_count, recovered);
    try std.testing.expectEqual(1, closures);
}
fn fillPipe(buffer: []const u8, count: usize) !void {
    var written = c.write(1, buffer.ptr, count);
    while (written >= 0) : (written = c.write(1, buffer.ptr, count)) {
        if (count == 1) {
            try std.testing.expectEqual(1, written);
        } else {
            try std.testing.expect(written > 0);
        }
    }
    try std.testing.expectEqual(.AGAIN, std.c.errno(written));
}
fn drainPipe(a: std.mem.Allocator, fd: c_int, buffer: []u8, output: ?*std.ArrayList(u8)) !void {
    var read = c.read(fd, buffer.ptr, buffer.len);
    while (read >= 0) : (read = c.read(fd, buffer.ptr, buffer.len)) {
        try std.testing.expect(read > 0);
        if (output) |bytes| try bytes.appendSlice(a, buffer[0..@intCast(read)]);
    }
    try std.testing.expectEqual(.AGAIN, std.c.errno(read));
}
fn serve(
    comptime Types: type,
    io: std.Io,
    a: std.mem.Allocator,
    connection: *Connection(Types),
) !u8 {
    var transport = try transport_api.Transport.init(a, io, connection.limits);
    defer transport.deinit();
    interrupts.store(0, .release);
    if (c.protean_native_signals_begin(interrupt) != 0) return error.IoUnavailable;
    defer c.protean_native_signals_end();
    var session: ?Session(Types) = if (connection.client) |client|
        try Session(Types).init(client.service)
    else
        null;
    const worker: ?*Session(Types) = if (session) |*owner| owner else null;
    var active_session = worker != null;
    defer if (active_session) {
        const slot = worker.?;
        slot.stop();
        if (slot.busy()) std.process.exit(74);
        slot.deinit() catch |err| {
            _ = reportFailure(err);
        };
    };
    var host: HostLoop(Types) = .{
        .transport = &transport,
        .connection = connection,
        .worker = worker,
    };
    while (true) { // tiger: event-loop -- stdio host loop until shutdown or EOF
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        if (try host.tick(arena.allocator())) |code| {
            if (worker) |slot| {
                active_session = false;
                slot.deinit() catch |err| {
                    _ = reportFailure(err);
                    return if (code != 0) code else 74;
                };
            }
            return code;
        }
    }
}
pub fn HostLoop(comptime Types: type) type {
    return struct {
        transport: *transport_api.Transport,
        connection: *Connection(Types),
        worker: ?*Session(Types),
        shutdown_at: ?i64 = null,
        code: u8 = 0,
        writable: bool = true,
        cancelled_owned: bool = false,
        pump_failed: bool = false,
        parked: bool = false,
        closed_notice: bool = false,
        progressed: bool = false,
        fn tick(self: *@This(), frame: std.mem.Allocator) !?u8 {
            self.progressed = false;
            const time = self.transport.now();
            const started = std.Io.Clock.awake.now(self.transport.io);
            try self.prepare(frame, time);
            try self.receive(frame, time);
            if (self.transport.eof or
                self.connection.closing or
                !self.writable or
                self.connection.shutdown != null)
            {
                if (self.shutdown_at == null) self.shutdown_at = time;
            }
            if (self.connection.closing and self.code == 0) self.code = 64;
            if (self.shutdown_at != null and
                self.connection.shutdown == null) self.connection.shutdown = .park;
            std.debug.assert(self.shutdown_at == null or self.connection.shutdown != null);
            const mode = self.connection.shutdown orelse .park;
            try self.progress(frame, time, mode);
            if (try self.shutdown(frame, time, mode)) |code| return code;
            if (!self.progressed) if (self.worker) |slot| {
                if (!slot.service.namespace.store.fenced) try slot.barrier();
            };
            self.observeStep(started);
            self.transport.wait(
                !self.parked and !self.connection.closing and self.transport.canAdmit(),
                if (self.worker) |slot| slot.wakeHandle() else -1,
                if (self.progressed) 0 else 20,
            ) catch {
                self.writable = false;
                self.code = 74;
                if (self.shutdown_at == null) self.shutdown_at = self.transport.now();
            };
            return null;
        }
        fn observeStep(self: *@This(), started: std.Io.Timestamp) void {
            const client = self.connection.client orelse return;
            const elapsed = started.durationTo(std.Io.Clock.awake.now(self.transport.io));
            const nanoseconds = std.math.cast(u64, @max(elapsed.nanoseconds, 0)) orelse
                std.math.maxInt(u64);
            const scheduling = &client.service.scheduling;
            scheduling.owner_step_ns_max = @max(scheduling.owner_step_ns_max, nanoseconds);
        }
        fn prepare(self: *@This(), frame: std.mem.Allocator, time: i64) !void {
            const signals = interrupts.load(.acquire);
            if (signals != 0 and self.shutdown_at == null) {
                self.shutdown_at = time;
                self.connection.shutdown = .cancel;
            }
            if (signals > 1) {
                if (self.worker) |slot| slot.stop();
                std.process.exit(2);
            }
            // Owner work can take longer than the output stall interval. Give the
            // nonblocking writer an opportunity before classifying elapsed time as
            // backpressure. A blocked writer makes no progress and still expires.
            if (self.writable) self.transport.flush(
                if (self.connection.client) |client| !client.service.profile.authority.revoked and
                    client.service.profile.authority.disclosure else true,
            ) catch {
                self.writable = false;
                self.code = 74;
                if (self.shutdown_at == null) self.shutdown_at = time;
            };
            self.transport.deadlines() catch |err| {
                _ = reportFailure(err);
                if (self.shutdown_at == null) self.shutdown_at = time;
                if (err == error.FrameTimeout) {
                    if (self.code != 64 and
                        self.writable and
                        self.transport.canAdmit()) try self.transport.enqueue(
                        try json.frame(
                            frame,
                            try protocol.failure(frame, .null, .InvalidRequest, "reconnect"),
                        ),
                        &.{},
                        false,
                    );
                    self.code = 64;
                } else {
                    self.writable = false;
                    // A stalled output channel is an I/O failure even with no task.
                    self.code = 74;
                }
            };
        }
        fn receive(self: *@This(), frame: std.mem.Allocator, time: i64) !void {
            // During explicit shutdown, bounded reads remain available while work
            // drains. Once parked, only queued output drains. Fatal framing and EOF
            // stop admissions immediately.
            if (!self.parked and
                !self.connection.closing and
                self.code == 0 and
                self.writable and
                !self.transport.eof and
                self.transport.canAdmit())
            {
                const incoming = self.transport.next() catch |err| blk: {
                    if (self.shutdown_at == null) self.shutdown_at = time;
                    self.connection.closing = true;
                    self.code = if (err == error.TruncatedFrame or
                        err == error.FrameTooLarge) 64 else 74;
                    if (err == error.FrameTooLarge and self.writable) try self.transport.enqueue(
                        try json.frame(
                            frame,
                            try protocol.failure(frame, .null, .InvalidRequest, "reconnect"),
                        ),
                        &.{},
                        false,
                    );
                    break :blk null;
                };
                if (incoming) |bytes| {
                    if (try self.parse(frame, bytes)) |value| try self.respond(frame, value.value);
                }
            }
        }
        fn parse(
            self: *@This(),
            frame: std.mem.Allocator,
            bytes: []const u8,
        ) !?std.json.Parsed(json.Value) {
            return json.parse(frame, bytes, .{}) catch |err| blk: {
                if (err == error.Capacity or err == error.OutOfMemory) {
                    self.connection.closing = true;
                    self.code = 64;
                }
                const fault = try protocol.failure(
                    frame,
                    .null,
                    if (err == error.DuplicateKey) .InvalidRequest else .ParseError,
                    "correct_request",
                );
                if (self.writable) try self.transport.enqueue(
                    try json.frame(frame, fault),
                    &.{},
                    false,
                );
                self.transport.consumed();
                self.progressed = true;
                break :blk null;
            };
        }
        fn respond(self: *@This(), frame: std.mem.Allocator, value: json.Value) !void {
            var id_buffer: [16]transport_api.Id = undefined;
            const ids = requestIds(value, &id_buffer);
            const admitted = blk: {
                self.transport.preflight(ids) catch |err| {
                    if (err == error.DuplicateId) {
                        self.connection.closing = true;
                        self.code = 64;
                        const fault = try protocol.failure(
                            frame,
                            .null,
                            .InvalidRequest,
                            "reconnect",
                        );
                        if (self.writable) try self.transport.enqueue(
                            try json.frame(frame, fault),
                            &.{},
                            false,
                        );
                        self.transport.consumed();
                    }
                    break :blk false;
                };
                break :blk true;
            };
            if (admitted) {
                if (try self.connection.reply(frame, value)) |encoded| {
                    try self.transport.enqueue(encoded, ids, self.connection.client != null);
                }
                self.transport.consumed();
                self.progressed = true;
            }
        }
        pub fn progress(self: *@This(), frame: std.mem.Allocator, time: i64, mode: Shutdown) !void {
            if (self.connection.client) |client| {
                const service = client.service;
                const slot = self.worker.?;
                if (service.namespace.store.fenced) {
                    if (self.shutdown_at == null) self.shutdown_at = time;
                    self.code = 74;
                    self.pump_failed = true;
                    if (slot.busy()) self.finishWorker(frame, time, .park, slot) catch |err| {
                        _ = reportFailure(err);
                    };
                    self.parked = !slot.busy();
                    return;
                }
                if (self.shutdown_at != null) service.rechecks.drain(
                    service.allocator,
                    service.recordingHost(),
                    if (mode == .cancel) service.placement_pending.items else &.{},
                );
                if (self.shutdown_at != null and mode == .cancel and !self.cancelled_owned) {
                    try service.cancelOwned(
                        frame,
                        self.connection.instance,
                        "host requested cancellation",
                    );
                    self.cancelled_owned = true;
                }
                try self.finishWorker(frame, time, mode, slot);
                const pump_idle = try self.pump(frame, time, mode, slot);
                if (self.writable and
                    self.shutdown_at == null and
                    !self.closed_notice and
                    self.transport.canAdmit())
                {
                    if (try client.notification(frame)) |notification| {
                        try self.transport.enqueue(try json.frame(frame, notification), &.{}, true);
                        self.progressed = true;
                    }
                }
                if (self.shutdown_at != null and
                    !self.parked and
                    !slot.busy() and
                    shutdownCanPark(
                        mode,
                        self.pump_failed,
                        pump_idle,
                        service.placementActive(),
                        service.shutdownWaiting(),
                    ))
                {
                    if (!service.namespace.store.fenced) try slot.park(frame);
                    std.debug.assert(self.shutdown_at != null and !slot.busy());
                    self.parked = true;
                    if (self.code == 0 and try service.shutdownIncomplete(frame)) self.code = 2;
                }
            } else if (self.shutdown_at != null) self.parked = true;
        }
        fn finishWorker(
            self: *@This(),
            frame: std.mem.Allocator,
            time: i64,
            mode: Shutdown,
            slot: *Session(Types),
        ) !void {
            const deadline_near = if (self.shutdown_at) |started|
                time - started >= self.connection.limits.output_stall_ms - 100
            else
                false;
            const completion = try slot.collect(
                frame,
                (self.shutdown_at != null and mode == .park) or deadline_near,
            );
            if (completion == .unknown and self.shutdown_at != null and self.code == 0)
                self.code = 2;
            if (completion != .none) self.progressed = true;
        }
        fn pump(
            self: *@This(),
            frame: std.mem.Allocator,
            time: i64,
            mode: Shutdown,
            slot: *Session(Types),
        ) !bool {
            if (self.parked or self.pump_failed or
                (self.shutdown_at != null and mode == .park)) return true;
            const step = slot.advance(frame) catch |err| {
                if (self.shutdown_at == null) self.shutdown_at = time;
                _ = reportFailure(err);
                self.pump_failed = true;
                self.code = if (err == error.Denied) 2 else 74;
                return true;
            };
            if (step != .idle) self.progressed = true;
            return step == .idle;
        }
        fn collectShutdownVerifications(self: *@This()) void {
            const slot = self.worker orelse return;
            if (!slot.verifying()) return;
            if (self.pump_failed or slot.service.namespace.store.fenced) {
                slot.stop();
                return;
            }
            const settled = slot.service.collectVerifications() catch |err| {
                _ = reportFailure(err);
                self.pump_failed = true;
                self.code = if (err == error.Denied) 2 else 74;
                slot.stop();
                return;
            };
            if (settled.progressed or settled.yield_adaptive) self.progressed = true;
        }
        pub fn shutdown(
            self: *@This(),
            frame: std.mem.Allocator,
            time: i64,
            mode: Shutdown,
        ) !?u8 {
            if (self.shutdown_at) |start| {
                if (self.parked or mode == .park or self.pump_failed)
                    self.collectShutdownVerifications();
                if (time - start >= self.connection.limits.output_stall_ms) {
                    // A joined worker is the only ordinary path to releasing the
                    // lock. At the hard deadline process exit terminates all native
                    // threads together; durable DISPATCHING recovers as UNKNOWN.
                    if (self.worker) |slot| slot.stop();
                    const worker_live = if (self.worker) |slot| slot.busy() else false;
                    const notice_pending = self.parked and
                        self.writable and
                        self.connection.initialized and
                        !self.closed_notice and
                        (self.code == 0 or
                            self.code == 2);
                    const disposition = shutdownDisposition(
                        self.code,
                        self.parked and !worker_live,
                        self.transport.count != 0 or notice_pending,
                    );
                    if (worker_live) std.process.exit(disposition);
                    return disposition;
                }
                if (self.parked) {
                    std.debug.assert(self.worker == null or !self.worker.?.busy());
                    const replaying = if (self.worker) |slot| slot.verifying() else false;
                    if (replaying) return null;
                    if (!self.closed_notice and
                        self.writable and
                        self.connection.initialized and
                        (self.code == 0 or
                            self.code == 2))
                    {
                        self.closed_notice = try queueClosed(
                            Types,
                            frame,
                            self.connection,
                            self.transport,
                            mode,
                            self.code,
                        );
                        if (self.closed_notice) self.progressed = true;
                    }
                    if (!self.writable or self.transport.count == 0) return self.code;
                }
            }
            return null;
        }
    };
}
fn printHelp(comptime Environment: type, io: std.Io) !void {
    try std.Io.File.stdout().writeStreamingAll(
        io,
        "Optional native placement: --placement-config FILE supplies a private " ++
            "signing-key file, pinned peers, disclosure policies and operator-selec" ++
            "ted transport commands. A model can select only configured peer names." ++
            " Copying an archive grants no placement custody.\n\n",
    );
    if (comptime @hasDecl(Environment, "configure")) {
        try std.Io.File.stdout().writeStreamingAll(
            io,
            "Configured application commands:\nvalidate --config FILE\nrun --config" ++
                " FILE --task TEXT --state-dir PATH --authorize-inference --credential-" ++
                "file FILE\nserve --transport stdio --config FILE --state-dir PATH [--a" ++
                "uthorize-inference --credential-file FILE]\nresume --state-dir PATH [-" ++
                "-task-id ID] [--config FILE] [--authorize-inference --credential-file " ++
                "FILE]\nUse --profile-task ID with serve to restore that task's frozen " ++
                "profile and snapshot.\nAn explicit --trust-root DER_FILE selects a TLS" ++
                " trust root. Credentials are never discovered.\n--test-provider select" ++
                "s loopback HTTPS with a built-in non-secret token; it requires --trust" ++
                "-root and rejects --credential-file.\nStatus/result read saved task da" ++
                "ta without loading execution configuration.\nOffline mode uses embedde" ++
                "d deterministic fixtures and requires --offline.\n" ++
                "ChatGPT: replace --credential-file FILE with --chatgpt-account LABEL.\n" ++
                "--siwc-bin ABSOLUTE_PATH selects the helper; --siwc-auth-dir ABSOLUTE_PATH " ++
                "selects its store and protects that root in every file-ingestion mode.\n" ++
                "validate --config FILE --chatgpt-account LABEL is offline " ++
                "structural validation.\n" ++
                "Resume can interpret retained captures without any credential selector.\n\n",
        );
    }
    try std.Io.File.stdout().writeStreamingAll(
        io,
        "Protean native application\n\n--help\ndescribe-build\nlicenses\ndemo -" ++
            "-offline --state-dir PATH\nserve --transport stdio --offline [--state-" ++
            "dir PATH]\nstatus|result|resume|cancel --offline --state-dir PATH [--t" ++
            "ask-id ID]\nrun --offline --state-dir PATH --input-json JSON [--operat" ++
            "ion-id ID]\nrespond --offline --state-dir PATH --task-id ID --question" ++
            "-id ID --question-revision N --request-digest SHA256 --answer-json JSO" ++
            "N [--operation-id ID]\nexport-checkpoint --offline --state-dir PATH [-" ++
            "-task-id ID] --output FILE\nimport-checkpoint --offline --state-dir NE" ++
            "W_PATH --input FILE [--operation-id ID]\n" ++
            "promote export DIR --offline --state-dir PATH\n\nA state directory enables d" ++
            "urable tasks. Without it, serve provides discovery only.\nTask selecti" ++
            "on is required when more than one applicable task exists.\nWith --oper" ++
            "ation-id, resume/cancel/respond require --task-id; resume also require" ++
            "s --expected-revision. Preserve those parameters on retries.\n" ++
            "--kosmos-realization core|direct overrides this build's default Kosmos " ++
            "realization for one launch; saved tasks remain compatible.\n",
    );
}
fn printManifest(
    comptime Types: type,
    comptime Environment: type,
    init: std.process.Init,
    assets: discovery.Assets,
    realization: evaluator.Realization,
) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var handlers = try registry.Registry.init(a, &Environment.handlers);
    defer handlers.deinit();
    var application = try discovery.Application.init(Types, a, assets, handlers);
    defer application.deinit();
    const report = try application.describeBuild(a, init.io, realization);
    try std.Io.File.stdout().writeStreamingAll(init.io, report);
    try std.Io.File.stdout().writeStreamingAll(init.io, "\n");
}
const LaunchOptions = struct {
    demo: bool,
    serving: bool,
    validating: bool,
    human: ?HumanCommand,
    promotion_directory: ?[]const u8 = null,
    offline: bool = false,
    test_provider: bool = false,
    stdio: bool = false,
    state_path: ?[]const u8 = null,
    config_path: ?[]const u8 = null,
    credential_path: ?[]const u8 = null,
    chatgpt_account: ?[]const u8 = null,
    siwc_bin: ?[]const u8 = null,
    siwc_auth_dir: ?[]const u8 = null,
    placement_path: ?[]const u8 = null,
    trust_root_path: ?[]const u8 = null,
    profile_task: ?[]const u8 = null,
    task_text: ?[]const u8 = null,
    authorize_inference: bool = false,
    realization: ?evaluator.Realization = null,
    human_options: HumanOptions = .{},
    fn parse(comptime Environment: type, command: []const u8, args: anytype) !LaunchOptions {
        var result: LaunchOptions = .{
            .demo = std.mem.eql(u8, command, "demo"),
            .serving = std.mem.eql(u8, command, "serve"),
            .validating = std.mem.eql(u8, command, "validate"),
            .human = std.meta.stringToEnum(HumanCommand, command),
        };
        if (std.mem.eql(u8, command, "promote")) {
            if (!std.mem.eql(u8, args.next() orelse return error.InvalidArguments, "export"))
                return error.InvalidArguments;
            const directory = args.next() orelse return error.InvalidArguments;
            if (!std.fs.path.isAbsolute(directory)) return error.InvalidArguments;
            result.promotion_directory = directory;
        } else if (!result.demo and !result.serving and !result.validating and result.human == null)
            return error.InvalidArguments;
        while (args.next()) |arg| {
            if (result.promotion_directory != null and
                !std.mem.eql(u8, arg, "--offline") and !std.mem.eql(u8, arg, "--state-dir"))
                return error.InvalidArguments;
            try result.consume(arg, args);
        }
        if (result.promotion_directory != null and !result.offline) return error.InvalidArguments;
        try result.validate(Environment);
        return result;
    }
    fn openState(
        self: LaunchOptions,
        a: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
    ) !Namespace {
        if (self.promotion_directory != null) return Namespace.openExisting(a, io, path);
        return Namespace.open(a, io, path);
    }
    fn consume(self: *LaunchOptions, arg: []const u8, args: anytype) !void {
        if (std.mem.eql(
            u8,
            arg,
            "--offline",
        ) and !self.offline) self.offline = true else if (std.mem.eql(
            u8,
            arg,
            "--test-provider",
        ) and !self.test_provider) self.test_provider = true else if (std.mem.eql(
            u8,
            arg,
            "--transport",
        ) and !self.stdio and self.serving) {
            if (!std.mem.eql(
                u8,
                args.next() orelse return error.InvalidArguments,
                "stdio",
            )) return error.InvalidArguments;
            self.stdio = true;
        } else if (std.mem.eql(u8, arg, "--state-dir") and self.state_path == null) {
            self.state_path = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--config") and self.config_path == null) {
            self.config_path = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--credential-file") and self.credential_path == null) {
            self.credential_path = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--placement-config") and self.placement_path == null) {
            self.placement_path = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--trust-root") and self.trust_root_path == null) {
            self.trust_root_path = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(
            u8,
            arg,
            "--profile-task",
        ) and self.serving and self.profile_task == null) {
            self.profile_task = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--authorize-inference") and !self.authorize_inference) {
            self.authorize_inference = true;
        } else if (std.mem.eql(u8, arg, "--kosmos-realization") and self.realization == null) {
            self.realization =
                try launchRealization(args.next() orelse return error.InvalidArguments);
        } else try self.consumeAuthentication(arg, args);
    }
    fn consumeAuthentication(self: *LaunchOptions, arg: []const u8, args: anytype) !void {
        if (std.mem.eql(u8, arg, "--chatgpt-account") and self.chatgpt_account == null) {
            self.chatgpt_account = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--siwc-bin") and self.siwc_bin == null) {
            self.siwc_bin = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(u8, arg, "--siwc-auth-dir") and self.siwc_auth_dir == null) {
            self.siwc_auth_dir = args.next() orelse return error.InvalidArguments;
        } else try self.consumeTask(arg, args);
    }
    fn consumeTask(self: *LaunchOptions, arg: []const u8, args: anytype) !void {
        if (std.mem.eql(
            u8,
            arg,
            "--task",
        ) and self.human == .run and self.task_text == null) {
            self.task_text = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(
            u8,
            arg,
            "--task-id",
        ) and
            self.human != null and
            self.human.? != .run and
            self.human.? != .@"import-checkpoint" and
            self.human_options.task_id == null)
        {
            self.human_options.task_id = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(
            u8,
            arg,
            "--input-json",
        ) and self.human == .run and self.human_options.input_json == null) {
            self.human_options.input_json = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(
            u8,
            arg,
            "--operation-id",
        ) and
            self.human != null and
            self.human.? != .status and
            self.human.? != .result and
            self.human.? != .@"export-checkpoint" and
            self.human_options.operation_id == null)
        {
            self.human_options.operation_id = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(
            u8,
            arg,
            "--expected-revision",
        ) and self.human == .@"resume" and self.human_options.expected_revision == null) {
            self.human_options.expected_revision = args.next() orelse return error.InvalidArguments;
        } else try self.consumeAnswer(arg, args);
    }
    fn consumeAnswer(self: *LaunchOptions, arg: []const u8, args: anytype) !void {
        if (std.mem.eql(
            u8,
            arg,
            "--answer-json",
        ) and self.human == .respond and self.human_options.answer.value == null) {
            self.human_options.answer.value = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(
            u8,
            arg,
            "--question-id",
        ) and self.human == .respond and self.human_options.answer.id == null) {
            self.human_options.answer.id = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(
            u8,
            arg,
            "--question-revision",
        ) and self.human == .respond and self.human_options.answer.revision == null) {
            self.human_options.answer.revision = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(
            u8,
            arg,
            "--request-digest",
        ) and self.human == .respond and self.human_options.answer.request == null) {
            self.human_options.answer.request = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(
            u8,
            arg,
            "--input",
        ) and self.human == .@"import-checkpoint" and self.human_options.checkpoint_input == null) {
            self.human_options.checkpoint_input = args.next() orelse return error.InvalidArguments;
        } else if (std.mem.eql(
            u8,
            arg,
            "--output",
        ) and
            self.human == .@"export-checkpoint" and
            self.human_options.checkpoint_output == null)
        {
            self.human_options.checkpoint_output = args.next() orelse return error.InvalidArguments;
        } else return error.InvalidArguments;
    }
    fn validateAuthentication(self: LaunchOptions) !void {
        if (self.chatgpt_account != null and self.credential_path != null)
            return error.ConflictingCredentialSources;
        if ((self.offline or self.test_provider) and
            (self.chatgpt_account != null or self.credential_path != null or self.siwc_bin != null))
            return error.InvalidArguments;
        if (self.chatgpt_account) |account| if (!@import("siwc.zig").validLabel(account))
            return error.InvalidChatGPTAccount;
        const new_task = self.human == .run or (self.serving and self.profile_task == null);
        if (new_task and self.siwc_bin != null and self.chatgpt_account == null)
            return error.MissingChatGPTSelection;
        if (new_task and self.authorize_inference and !self.test_provider and !self.offline and
            self.chatgpt_account == null and self.credential_path == null)
            return error.MissingCredentialSource;
        for ([_]?[]const u8{ self.siwc_bin, self.siwc_auth_dir }) |value|
            if (value) |path| if (!std.fs.path.isAbsolute(path) or
                std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidArguments;
    }
    fn validate(self: LaunchOptions, comptime Environment: type) !void {
        try self.validateAuthentication();
        if ((self.serving and
            !self.stdio) or
            (!self.serving and
                !self.validating and
                self.state_path == null) or
            (self.human == .run and
                self.human_options.input_json == null and
                self.task_text == null)) return error.InvalidArguments;
        if ((self.demo and
            !self.offline) or
            (self.validating and
                self.state_path != null) or
            (self.offline and
                self.authorize_inference) or
            (self.task_text != null and
                self.human_options.input_json != null) or
            (self.profile_task != null and
                self.state_path == null)) return error.InvalidArguments;
        if (self.test_provider and
            (self.offline or
                self.credential_path != null or
                self.trust_root_path == null)) return error.InvalidArguments;
        if (comptime !@hasDecl(Environment, "configure")) {
            if (!self.offline or
                self.validating or
                self.config_path != null or
                self.credential_path != null or
                self.trust_root_path != null or
                self.profile_task != null or
                self.authorize_inference or
                self.test_provider) return error.InvalidArguments;
        }
        if (self.human == .respond and
            (self.human_options.answer.value == null or
                self.human_options.answer.id == null or
                self.human_options.answer.revision == null or
                self.human_options.answer.request == null)) return error.InvalidArguments;
        // A caller-named operation must not reselect mutable parameters on retry.
        if (self.human_options.operation_id != null and
            (self.human == .@"resume" or
                self.human == .cancel or
                self.human == .respond))
        {
            if (self.human_options.task_id == null or
                (self.human == .@"resume" and
                    self.human_options.expected_revision == null)) return error.InvalidArguments;
        }
        if ((self.human == .@"import-checkpoint" and
            self.human_options.checkpoint_input == null) or
            (self.human == .@"export-checkpoint" and
                self.human_options.checkpoint_output == null)) return error.InvalidArguments;
    }
};

fn launchRealization(text: []const u8) !evaluator.Realization {
    if (std.meta.stringToEnum(evaluator.Realization, text)) |selected| return selected;
    if (std.mem.eql(u8, text, "lockstep")) return error.UnsupportedRealization;
    return error.InvalidArguments;
}

test "launch realization selects core or direct and lockstep only in test builds" {
    try std.testing.expectEqual(.core, try launchRealization("core"));
    try std.testing.expectEqual(.direct, try launchRealization("direct"));
    try std.testing.expectEqual(.lockstep, try launchRealization("lockstep"));
    try std.testing.expectError(error.InvalidArguments, launchRealization("Direct"));
    const Arguments = struct {
        items: []const []const u8,
        index: usize = 0,
        fn next(self: *@This()) ?[]const u8 {
            if (self.index == self.items.len) return null;
            self.index += 1;
            return self.items[self.index - 1];
        }
    };
    const flag = "--kosmos-realization";
    var direct: Arguments = .{ .items = &.{ "--offline", "--state-dir", "s", flag, "direct" } };
    const options = try LaunchOptions.parse(struct {}, "status", &direct);
    try std.testing.expectEqual(.direct, options.realization.?);
    var omitted: Arguments = .{ .items = &.{ "--offline", "--state-dir", "s" } };
    const unselected = try LaunchOptions.parse(struct {}, "status", &omitted);
    try std.testing.expect(unselected.realization == null);
    for ([_][]const []const u8{
        &.{ "--offline", "--state-dir", "s", flag, "core", flag, "core" },
        &.{ "--offline", "--state-dir", "s", flag },
        &.{ "--offline", "--state-dir", "s", flag, "lockstep-candidate" },
    }) |items| {
        var rejected: Arguments = .{ .items = items };
        try std.testing.expectError(
            error.InvalidArguments,
            LaunchOptions.parse(struct {}, "status", &rejected),
        );
    }
}

test "launch profiles carry no realization" {
    try std.testing.expect(!@hasField(tasks.Profile, "realization"));
}

fn newInstance(io: std.Io) ![32]u8 {
    var bytes: [16]u8 = undefined;
    try io.randomSecure(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}

fn namespaceCode(err: anyerror) !u8 {
    return switch (err) {
        error.Busy => 75,
        error.UnsafeStatePath, error.ForeignNamespace => 64,
        error.UnsupportedStateFormat, error.MissingNamespace => err,
        else => 74,
    };
}

fn promotionCode(err: anyerror) u8 {
    _ = reportFailure(err);
    return switch (err) {
        error.InvalidArguments, error.NotDir, error.SymLinkLoop, error.NameTooLong => 64,
        error.Busy => 75,
        else => 74,
    };
}

fn decimal(a: std.mem.Allocator, value: u64) !json.Value {
    return json.string(try std.fmt.allocPrint(a, "{d}", .{value}));
}

fn schedulingReport(a: std.mem.Allocator, service: anytype) !json.Value {
    var result = json.object();
    const scheduling = &service.scheduling;
    try json.put(a, &result, "attempts", try decimal(a, service.attempts.items.items.len));
    var builds: usize = 0;
    for (service.attempts.items.items) |work| {
        if (work.operation == .workspace_build) builds += 1;
    }
    try json.put(a, &result, "builds", try decimal(a, builds));
    try json.put(a, &result, "resident_releases", try decimal(a, scheduling.resident_releases));
    try json.put(a, &result, "owner_step_ns_max", try decimal(a, scheduling.owner_step_ns_max));
    scheduling.owner_step_ns_max = 0;
    return result;
}

fn hexadecimal(a: std.mem.Allocator, bytes: anytype) !json.Value {
    return json.string(try a.dupe(u8, &std.fmt.bytesToHex(bytes, .lower)));
}

fn certifiedPair(
    a: std.mem.Allocator,
    result: *json.Value,
    pair: certification.Code,
    witness: certification.Witness,
) !void {
    try json.put(a, result, "artifact", try hexadecimal(a, pair.artifact));
    try json.put(a, result, "compiler", try hexadecimal(a, pair.compiler));
    try json.put(a, result, "code", try hexadecimal(a, pair.code));
    var mismatch = json.object();
    inline for (.{ "issuer", "sequence", "step", "field" }) |name|
        try json.put(a, &mismatch, name, try decimal(a, @field(witness, name)));
    try json.put(a, result, "witness", mismatch);
}

pub fn certificationReport(a: std.mem.Allocator, owner: *certification.Owner) !json.Value {
    var result = json.object();
    var samples: certification.Owner.Samples = .{};
    defer samples.fences.deinit(a);
    defer samples.suspects.deinit(a);
    const statistics = try owner.summary(a, &samples);
    inline for (@typeInfo(certification.Statistics).@"struct".field_names) |name|
        try json.put(a, &result, name, try decimal(a, @field(statistics, name)));
    var fences: std.array_list.Managed(json.Value) = .init(a);
    for (samples.fences.items) |value| {
        var fence = json.object();
        try certifiedPair(a, &fence, value.pair, value.witness);
        try json.put(a, &fence, "publications", try decimal(a, value.publications));
        try fences.append(fence);
    }
    try json.put(a, &result, "fences", .{ .array = fences });
    var suspects: std.array_list.Managed(json.Value) = .init(a);
    for (samples.suspects.items) |value| {
        var subject = json.object();
        try json.put(a, &subject, "task_id", try hexadecimal(a, value.task));
        try json.put(a, &subject, "work_id", if (value.has_work != 0)
            try hexadecimal(a, value.work)
        else
            .null);
        try certifiedPair(a, &subject, value.pair, value.witness);
        inline for (.{ "first", "last", "uses", "unchecked" }) |name|
            try json.put(a, &subject, name, try decimal(a, @field(value, name)));
        try suspects.append(subject);
    }
    try json.put(a, &result, "suspected", .{ .array = suspects });
    return result;
}

test "placement overload identifies pending preparation independently of resource errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host: Connection(CloseTestTypes) = undefined;
    var client: client_api.Client(CloseTestTypes) = undefined;
    const errors = [_]anyerror{
        error.Capacity,
        error.OutOfMemory,
        error.PreparationPending,
        error.WorkRetryPending,
        error.Overloaded,
        error.PeerBusy,
    };
    for (errors) |err| {
        const reply = try host.clientFailure(a, .{
            .id = json.string("1"),
            .method = .placement,
            .params = json.object(),
        }, &client, err);
        const fault = json.get(reply, "error").?;
        try std.testing.expectEqualStrings("Overloaded", (json.get(fault, "message").?).string);
        const details = json.get(fault, "data").?;
        try std.testing.expectEqualStrings(
            "retry_same_operation_or_inspect",
            (json.get(details, "recovery").?).string,
        );
        const pending = json.get(details, "preparation_pending");
        if (err == error.PreparationPending)
            try std.testing.expect(pending.?.bool)
        else
            try std.testing.expect(pending == null);
        const waiting = json.get(details, "work_retry_pending");
        if (err == error.WorkRetryPending)
            try std.testing.expect(waiting.?.bool)
        else
            try std.testing.expect(waiting == null);
    }
}
