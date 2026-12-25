//! Embedded application/handler agreement and offline protocol discovery.
const std = @import("std");
const data = @import("horos_data");
const json = @import("json.zig");
const values = @import("values.zig");
const protocol = @import("protocol.zig");
const registry = @import("registry.zig");
const contracts = @import("protean_contracts");
const Sha256 = @import("protean_content").Sha256;
const Content = @import("store.zig").Content;

pub const Assets = struct { image: []const u8, application: []const u8, manifest: []const u8 };
/// Non-secret identities derived from the currently admitted launch profile.
pub const LaunchProfile = struct { id: []const u8, sha256: [32]u8, resource_identity: [32]u8 };

pub const Artifact = struct {
    bytes: []const u8,
    sha256: [32]u8,
    schema_id: []const u8 = "",

    fn freeze(a: std.mem.Allocator, value: json.Value, schema_id: []const u8) !Artifact {
        const bytes = try json.canonical(a, value);
        var sha256: [32]u8 = undefined;
        Sha256.hash(bytes, &sha256, .{});
        return .{ .bytes = bytes, .sha256 = sha256, .schema_id = schema_id };
    }
    fn reference(self: Artifact, a: std.mem.Allocator) !json.Value {
        var result = json.object();
        const id = try a.dupe(u8, &std.fmt.bytesToHex(self.sha256, .lower));
        try json.put(a, &result, "artifact_id", json.string(id));
        try json.put(a, &result, "sha256", json.string(id));
        try json.put(
            a,
            &result,
            "bytes",
            json.string(try std.fmt.allocPrint(a, "{d}", .{self.bytes.len})),
        );
        try json.put(a, &result, "media_type", json.string("application/json"));
        try json.put(a, &result, "schema_id", json.string(self.schema_id));
        try json.put(a, &result, "retention", json.string("embedded"));
        return result;
    }
};

pub const ArtifactRequest = struct { id: [32]u8, offset: u64, length: u32 };
pub fn artifactRequest(params: json.Value) !ArtifactRequest {
    const id = try json.text(json.get(params, "artifact_id") orelse return error.InvalidParams);
    if (id.len != 64) return error.InvalidParams;
    var request: ArtifactRequest = .{
        .id = undefined,
        .offset = try json.decimal(
            u64,
            json.get(params, "offset") orelse return error.InvalidParams,
        ),
        .length = try json.decimal(
            u32,
            json.get(params, "length") orelse return error.InvalidParams,
        ),
    };
    if (request.length == 0 or
        request.length > (protocol.Limits{}).artifact_chunk_bytes)
    {
        return error.InvalidParams;
    }
    _ = std.fmt.hexToBytes(&request.id, id) catch return error.InvalidParams;
    return request;
}

/// Shared bounded wire projection; callers own artifact lookup and authority.
pub fn artifactChunk(
    a: std.mem.Allocator,
    artifact: Artifact,
    offset: u64,
    length: u32,
) !json.Value {
    if (length == 0 or
        length > (protocol.Limits{}).artifact_chunk_bytes or
        offset > artifact.bytes.len)
    {
        return error.InvalidParams;
    }
    const start: usize = @intCast(offset);
    const end = start + @min(length, artifact.bytes.len - start);
    const chunk = artifact.bytes[start..end];
    return artifactRange(a, artifact.sha256, artifact.bytes.len, offset, chunk);
}

/// Project a range already acquired and integrity-checked by its owning store.
pub fn artifactRange(
    a: std.mem.Allocator,
    sha256: [32]u8,
    total: u64,
    offset: u64,
    chunk: []const u8,
) !json.Value {
    if (offset > total or
        chunk.len > total - offset or
        chunk.len > (protocol.Limits{}).artifact_chunk_bytes)
    {
        return error.InvalidParams;
    }
    const end = offset + chunk.len;
    const base64 = try a.alloc(u8, std.base64.url_safe_no_pad.Encoder.calcSize(chunk.len));
    var result = json.object();
    try json.put(a, &result, "encoding", json.string("base64url"));
    try json.put(
        a,
        &result,
        "data",
        json.string(std.base64.url_safe_no_pad.Encoder.encode(base64, chunk)),
    );
    try json.put(
        a,
        &result,
        "sha256",
        json.string(try a.dupe(u8, &std.fmt.bytesToHex(sha256, .lower))),
    );
    try json.put(
        a,
        &result,
        "total_bytes",
        json.string(try std.fmt.allocPrint(a, "{d}", .{total})),
    );
    try json.put(a, &result, "next_offset", json.string(try std.fmt.allocPrint(a, "{d}", .{end})));
    try json.put(a, &result, "eof", .{ .bool = end == total });
    return result;
}

fn publicMetadata(a: std.mem.Allocator, metadata: json.Value) !json.Value {
    var result = json.object();
    for ([_][]const u8{
        "application_id",
        "application_version",
        "client_mapping",
        "input",
        "output",
        "failure",
        "answer",
        "message",
        "capabilities",
    }) |key|
        try json.put(a, &result, key, metadata.object.get(key) orelse return error.InvalidAssets);
    return result;
}

pub fn digest(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var hash: [32]u8 = undefined;
    Sha256.hash(bytes, &hash, .{});
    return a.dupe(u8, &std.fmt.bytesToHex(hash, .lower));
}

pub const SeedController = struct { source: Content, descriptor: []const u8 };

pub const Application = struct {
    arena: std.heap.ArenaAllocator,
    metadata: json.Value,
    manifest: json.Value,
    manifest_id: []const u8,
    image: Content,
    image_identity: [32]u8,
    controller: ?SeedController = null,
    protocol_schema: json.Value = .null,
    protocol_schema_sha256: []const u8 = "",
    public_metadata: json.Value = .null,
    schema_artifacts: [2]?Artifact = @splat(null),
    execution_mode: enum { offline, live } = .offline,

    const Admission = struct { image: Content, image_identity: [32]u8, descriptor: ?[]const u8 };

    pub fn init(
        comptime Types: type,
        a: std.mem.Allocator,
        assets: Assets,
        handlers: registry.Registry,
    ) !Application {
        var temporary = std.heap.ArenaAllocator.init(a);
        defer temporary.deinit();
        const storage = temporary.allocator();
        const metadata = try json.parseAsset(storage, assets.application, assets.application.len);
        const manifest = try json.parseAsset(storage, assets.manifest, assets.manifest.len);
        const image = try admitMetadata(Types, storage, assets, metadata.value, manifest.value);
        const admitted = try data.program_image.Admitted.decode(a, assets.image);
        defer admitted.deinit();
        const image_identity = admitted.identity();
        try sameField(
            metadata.value,
            "program_identity",
            &std.fmt.bytesToHex(image_identity, .lower),
        );
        var validation_arena = std.heap.ArenaAllocator.init(a);
        defer validation_arena.deinit();
        const scratch = validation_arena.allocator();
        try admitSchemas(Types, scratch, metadata.value);
        try admitCapabilities(Types, scratch, metadata.value, handlers);
        const descriptor = try admitController(
            Types,
            storage,
            scratch,
            metadata.value,
            admitted,
            handlers,
        );
        return retain(a, storage, assets, metadata.value, manifest.value, .{
            .image = image,
            .image_identity = image_identity,
            .descriptor = descriptor,
        });
    }

    fn admitMetadata(
        comptime Types: type,
        storage: std.mem.Allocator,
        assets: Assets,
        metadata: json.Value,
        manifest: json.Value,
    ) !Content {
        try sameField(metadata, "format", "agent-native-application/v1");
        try sameField(metadata, "application_id", Types.application_id);
        try sameField(metadata, "application_version", Types.application_version);
        const client_mapping = values.schemas.client_mapping;
        try sameField(metadata, "client_mapping", client_mapping);
        const image: Content = .of(assets.image);
        const program_sha256 = std.fmt.bytesToHex(image.reference.digest, .lower);
        sameField(metadata, "program_sha256", &program_sha256) catch
            return error.ApplicationProgramDigestMismatch;
        try sameField(manifest, "format", "agent-native-build/v2");
        try sameField(manifest, "client_mapping", client_mapping);
        try sameField(
            manifest,
            "state_format",
            std.fmt.comptimePrint("agent-native-state/{d}", .{@import("store.zig").format}),
        );
        sameField(manifest, "program_sha256", &program_sha256) catch
            return error.ManifestProgramDigestMismatch;
        try sameField(
            manifest,
            "application_assets_sha256",
            try digest(storage, assets.application),
        );
        return image;
    }

    fn admitSchemas(comptime Types: type, scratch: std.mem.Allocator, metadata: json.Value) !void {
        inline for (.{
            .{ "input", Types.Input, Types.input_schema_id },
            .{ "output", Types.Output, Types.output_schema_id },
            .{ "failure", Types.Failure, Types.failure_schema_id },
            .{ "answer", Types.Answer, Types.answer_schema_id },
            .{ "message", Types.Message, Types.message_schema_id },
        }) |item| {
            const schema = json.get(metadata, item[0]) orelse return error.InvalidAssets;
            try sameField(schema, "schema_id", item[2]);
            const bytes = try values.schemaBytes(item[1], scratch);
            try sameField(schema, "wire_sha256", try digest(scratch, bytes));
            const client = try json.parseAsset(
                scratch,
                &values.schemas.ClientSchema(item[1]).value,
                values.schemas.ClientSchema(item[1]).value.len,
            );
            if (!std.mem.eql(
                u8,
                try json.canonical(scratch, client.value),
                try json.canonical(
                    scratch,
                    json.get(schema, "json") orelse return error.InvalidAssets,
                ),
            ))
                return error.ClientJsonSchemaMismatch;
        }
    }

    fn admitCapabilities(
        comptime Types: type,
        scratch: std.mem.Allocator,
        metadata: json.Value,
        handlers: registry.Registry,
    ) !void {
        const capabilities = json.get(
            metadata,
            "capabilities",
        ) orelse return error.InvalidAssets;
        var root_capabilities: usize = 0;
        for (handlers.entries) |entry| if (!entry.declaration.workspace_only) {
            root_capabilities += 1;
        };
        if (capabilities != .array or
            capabilities.array.items.len != root_capabilities)
        {
            return error.CapabilityCountMismatch;
        }
        for (handlers.entries) |entry| {
            if (entry.declaration.workspace_only) continue;
            switch (entry.declaration.kind) {
                .question => {
                    if (!std.mem.eql(
                        u8,
                        entry.declaration.answer_schema_id.?,
                        Types.answer_schema_id,
                    ) or
                        !std.mem.eql(
                            u8,
                            entry.resume_schema,
                            try values.schemaBytes(Types.Answer, scratch),
                        )) return error.QuestionSchemaMismatch;
                },
                .inbox => {
                    if (!std.mem.eql(
                        u8,
                        entry.payload_schema,
                        try values.schemaBytes(void, scratch),
                    ) or
                        !std.mem.eql(
                            u8,
                            entry.resume_schema,
                            try values.schemaBytes(contracts.InboxReply(Types.Message), scratch),
                        )) return error.InboxSchemaMismatch;
                },
                .leaf, .workspace => {},
            }
            try validateCapability(scratch, capabilities.array.items, entry);
        }
    }

    fn admitControllerImports(
        scratch: std.mem.Allocator,
        program: data.activation.Program,
        descriptor: contracts.controller.Descriptor,
        handlers: registry.Registry,
    ) !void {
        for (descriptor.imports.items) |binding| {
            const effect = for (program.effects) |effect| {
                if (std.mem.eql(u8, effect.identity, binding.identity.bytes)) break effect;
            } else return error.InvalidAssets;
            if (!std.mem.eql(
                u8,
                binding.payload.bytes,
                try data.schema.encodeOwned(scratch, program.schemas, effect.payload),
            ) or
                !std.mem.eql(
                    u8,
                    binding.result.bytes,
                    try data.schema.encodeOwned(scratch, program.schemas, effect.result),
                )) return error.InvalidAssets;
            const handler = for (handlers.entries) |candidate| {
                if (candidate.declaration.controller_import == binding.import) break candidate;
            } else return error.InvalidAssets;
            const payload = if (binding.import == .deliberate) program.schemas[
                @intCast(effect.payload)
            ].product[0] else effect.payload;
            if (!std.mem.eql(
                u8,
                handler.payload_schema,
                try data.schema.encodeOwned(scratch, program.schemas, payload),
            ) or !std.mem.eql(
                u8,
                handler.resume_schema,
                binding.result.bytes,
            )) return error.InvalidAssets;
            if (binding.import == .deliberate) {
                const gate = for (program.effects) |candidate| {
                    if (std.mem.eql(
                        u8,
                        candidate.identity,
                        contracts.controller.handoff_identity,
                    )) break candidate;
                } else return error.InvalidAssets;
                if (!std.mem.eql(
                    u8,
                    (binding.public_result orelse return error.InvalidAssets).bytes,
                    try data.schema.encodeOwned(scratch, program.schemas, gate.result),
                ) or !std.mem.eql(
                    u8,
                    descriptor.handoff_payload.bytes,
                    try data.schema.encodeOwned(scratch, program.schemas, gate.payload),
                )) return error.InvalidAssets;
            } else if (binding.public_result != null) return error.InvalidAssets;
        }
    }

    fn admitController(
        comptime Types: type,
        storage: std.mem.Allocator,
        scratch: std.mem.Allocator,
        metadata: json.Value,
        admitted: *const data.program_image.Admitted,
        handlers: registry.Registry,
    ) !?[]const u8 {
        return if (json.get(metadata, "controller")) |item| if (item != .null) blk: {
            if (comptime !@hasDecl(Types, "ControllerInput")) return error.InvalidAssets;
            const encoded = try json.text(
                json.get(item, "descriptor_base64url") orelse return error.InvalidAssets,
            );
            const bytes = try scratch.alloc(
                u8,
                try std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(encoded),
            );
            try std.base64.url_safe_no_pad.Decoder.decode(bytes, encoded);
            var descriptor = try contracts.decodeOwned(
                contracts.controller.Descriptor,
                scratch,
                bytes,
            );
            defer descriptor.deinit();
            if (!std.mem.eql(
                u8,
                descriptor.value.contract.bytes,
                contracts.controller.identity,
            )) return error.InvalidAssets;
            const program = admitted.program();
            const entry = program.functions[@intCast(program.roots.entry)];
            if (entry.inputs.len != 1) return error.InvalidAssets;
            if (comptime @hasDecl(Types, "ControllerInput")) {
                const input_schema = try data.schema.encodeOwned(
                    scratch,
                    program.schemas,
                    entry.layout.slots[@intCast(entry.inputs[0])],
                );
                if (!std.mem.eql(
                    u8,
                    input_schema,
                    try values.schemaBytes(Types.ControllerInput, scratch),
                )) return error.InvalidAssets;
            }
            try admitControllerImports(scratch, program, descriptor.value, handlers);
            _ = try json.text(json.get(item, "source_records") orelse return error.InvalidAssets);
            break :blk try storage.dupe(u8, bytes);
        } else null else null;
    }

    fn retain(
        a: std.mem.Allocator,
        storage: std.mem.Allocator,
        assets: Assets,
        metadata: json.Value,
        manifest: json.Value,
        admission: Admission,
    ) !Application {
        const protocol_schema = try @import("schemas.zig").document(storage, metadata, .{});
        const public_metadata = try publicMetadata(storage, metadata);
        const application_artifact = try Artifact.freeze(
            storage,
            public_metadata,
            "agent-native-discovery.application.v1",
        );
        const protocol_artifact = try Artifact.freeze(
            storage,
            protocol_schema,
            "agent-host.protocol-schema.v2",
        );
        const manifest_id = try digest(storage, assets.manifest);
        const protocol_digest = try storage.dupe(
            u8,
            &std.fmt.bytesToHex(protocol_artifact.sha256, .lower),
        );
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const retained = arena.allocator();
        const retained_metadata = try json.copy(retained, metadata);
        const retained_protocol = try json.copy(retained, protocol_schema);
        const retained_manifest = try json.copy(retained, manifest);
        const retained_public = try publicMetadata(retained, retained_metadata);
        const retained_controller: ?SeedController = if (admission.descriptor) |descriptor| .{
            .source = .of(try json.text(
                json.get(json.get(retained_metadata, "controller").?, "source_records").?,
            )),
            .descriptor = try retained.dupe(u8, descriptor),
        } else null;
        const retained_application_artifact: Artifact = .{
            .bytes = try retained.dupe(u8, application_artifact.bytes),
            .sha256 = application_artifact.sha256,
            .schema_id = application_artifact.schema_id,
        };
        const retained_protocol_artifact: Artifact = .{
            .bytes = try retained.dupe(u8, protocol_artifact.bytes),
            .sha256 = protocol_artifact.sha256,
            .schema_id = protocol_artifact.schema_id,
        };
        const retained_manifest_id = try retained.dupe(u8, manifest_id);
        const retained_protocol_digest = try retained.dupe(u8, protocol_digest);
        return .{
            .arena = arena,
            .metadata = retained_metadata,
            .manifest = retained_manifest,
            .manifest_id = retained_manifest_id,
            .image = admission.image,
            .image_identity = admission.image_identity,
            .controller = retained_controller,
            .protocol_schema = retained_protocol,
            .protocol_schema_sha256 = retained_protocol_digest,
            .public_metadata = retained_public,
            .schema_artifacts = .{
                retained_application_artifact,
                retained_protocol_artifact,
            },
        };
    }

    pub fn deinit(self: *Application) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn borrows(self: *const Application, assets: Assets) bool {
        return self.image.bytes.ptr == assets.image.ptr and
            self.image.bytes.len == assets.image.len;
    }

    pub fn describeBuild(
        self: *const Application,
        a: std.mem.Allocator,
        io: std.Io,
        realization: @import("protean_evaluator").Realization,
    ) ![]u8 {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const scratch = arena.allocator();
        const artifact = try @import("identity.zig").executable(io);
        var report: json.Value = .{ .object = try self.manifest.object.clone(scratch) };
        const sha256 = std.fmt.bytesToHex(artifact.sha256, .lower);
        try json.put(scratch, &report, "artifact_sha256", json.string(&sha256));
        try json.put(scratch, &report, "artifact_bytes", json.string(
            try std.fmt.allocPrint(scratch, "{d}", .{artifact.bytes}),
        ));
        try json.put(scratch, &report, "artifact_zig_backend", json.string(
            @tagName(@import("builtin").zig_backend),
        ));
        try json.put(scratch, &report, "embedded_manifest_sha256", json.string(self.manifest_id));
        try json.put(scratch, &report, "kosmos_realization", json.string(@tagName(realization)));
        try json.put(scratch, &report, "protocol_schema_sha256", json.string(
            self.protocol_schema_sha256,
        ));
        return json.canonical(a, report);
    }

    pub fn schemaArtifact(self: Application, id: [32]u8) !Artifact {
        for (self.schema_artifacts) |candidate| if (candidate) |artifact| {
            if (std.mem.eql(u8, &id, &artifact.sha256)) return artifact;
        };
        return error.ArtifactUnavailable;
    }
    pub fn readSchemaArtifact(
        self: Application,
        a: std.mem.Allocator,
        params: json.Value,
    ) !json.Value {
        if (json.get(params, "question_id") != null) return error.InvalidParams;
        const request = try artifactRequest(params);
        return artifactChunk(
            a,
            try self.schemaArtifact(request.id),
            request.offset,
            request.length,
        );
    }

    /// This projection is deliberately bounded; larger schema/resource assets
    /// are retained for the authorized artifact service rather than truncated.
    fn describeMethods(a: std.mem.Allocator, params: json.Value) !json.Value {
        const cursor: usize = if (json.get(params, "cursor")) |value|
            try json.decimal(usize, value)
        else
            0;
        const limit: usize = if (json.get(params, "limit")) |value| blk: {
            if (value != .number_string) return error.InvalidParams;
            break :blk try json.numberInteger(usize, value.number_string);
        } else 16;
        if (limit == 0 or limit > 16) return error.InvalidParams;
        const info = @typeInfo(protocol.Method).@"enum";
        const count = info.field_names.len;
        if (cursor > count) return error.InvalidParams;
        const end = @min(count, cursor + limit);
        var methods: std.array_list.Managed(json.Value) = .init(a);
        var i: usize = 0;
        inline for (info.field_names) |name| {
            if (i >= cursor and i < end) {
                var method = json.object();
                try json.put(a, &method, "name", json.string(name));
                const fields = protocol.fields(@field(protocol.Method, name));
                var required: std.array_list.Managed(json.Value) = .init(a);
                var optional: std.array_list.Managed(json.Value) = .init(a);
                for (fields.required) |key| try required.append(json.string(key));
                for (fields.optional) |key| try optional.append(json.string(key));
                try json.put(a, &method, "required_fields", .{ .array = required });
                try json.put(a, &method, "optional_fields", .{ .array = optional });
                try json.put(
                    a,
                    &method,
                    "params_schema",
                    json.string("#/$defs/" ++ name ++ ".params"),
                );
                try json.put(
                    a,
                    &method,
                    "result_schema",
                    json.string("#/$defs/" ++ name ++ ".result"),
                );
                try methods.append(method);
            }
            i += 1;
        }
        var result = json.object();
        try json.put(a, &result, "methods", .{ .array = methods });
        try json.put(
            a,
            &result,
            "next_cursor",
            if (end < count) json.string(try std.fmt.allocPrint(a, "{d}", .{end})) else .null,
        );
        return result;
    }

    fn describeProfile(a: std.mem.Allocator, launch: ?LaunchProfile) !json.Value {
        var profile: json.Value = .null;
        if (launch) |admitted| {
            profile = json.object();
            try json.put(a, &profile, "id", json.string(admitted.id));
            try json.put(
                a,
                &profile,
                "sha256",
                json.string(try a.dupe(u8, &std.fmt.bytesToHex(admitted.sha256, .lower))),
            );
            try json.put(
                a,
                &profile,
                "resource_identity",
                json.string(
                    try a.dupe(u8, &std.fmt.bytesToHex(admitted.resource_identity, .lower)),
                ),
            );
        }
        return profile;
    }

    pub fn describe(
        self: Application,
        a: std.mem.Allocator,
        params: json.Value,
        launch: ?LaunchProfile,
    ) !json.Value {
        const schema_artifact = self.schema_artifacts[1].?;
        const protocol_schema = self.protocol_schema;
        if (json.get(params, "application_id")) |id| {
            const expected = try json.text(self.metadata.object.get("application_id").?);
            if (id != .string or !std.mem.eql(u8, id.string, expected)) return error.NotFound;
        }
        var result = try describeMethods(a, params);
        var app = json.object();
        for ([_][]const u8{
            "application_id",
            "application_version",
            "client_mapping",
        }) |key| try json.put(a, &app, key, self.public_metadata.object.get(key).?);
        try json.put(a, &app, "metadata_ref", try self.schema_artifacts[0].?.reference(a));
        try json.put(a, &result, "application", app);
        try json.put(a, &result, "execution_mode", json.string(@tagName(self.execution_mode)));
        const profile = try describeProfile(a, launch);
        try json.put(a, &result, "profile", profile);
        const protocol_ref = try schema_artifact.reference(a);
        try json.put(a, &result, "protocol_schema_ref", protocol_ref);
        if (!try fitsDescription(a, result)) return error.Capacity;
        // Inline only when the complete projection fits. Independent per-asset
        // limits do not compose into a bounded response (or a 16-call batch).
        if (self.schema_artifacts[0].?.bytes.len <= (protocol.Limits{}).inline_bytes) {
            try json.put(a, &result, "application", self.public_metadata);
            if (!try fitsDescription(a, result)) try json.put(a, &result, "application", app);
        }
        if (schema_artifact.bytes.len <= (protocol.Limits{}).inline_bytes) {
            _ = result.object.swapRemove("protocol_schema_ref");
            try json.put(a, &result, "protocol_schema", protocol_schema);
            if (!try fitsDescription(a, result)) {
                _ = result.object.swapRemove("protocol_schema");
                try json.put(a, &result, "protocol_schema_ref", protocol_ref);
            }
        }
        return result;
    }
};

fn validateCapability(
    a: std.mem.Allocator,
    capabilities: []const json.Value,
    entry: registry.Entry,
) !void {
    var matches: usize = 0;
    for (capabilities) |capability| {
        const id = json.get(capability, "identity") orelse return error.InvalidAssets;
        if (id != .string or !std.mem.eql(u8, id.string, entry.declaration.identity)) continue;
        const role = try json.text(
            json.get(capability, "resource_role") orelse return error.InvalidAssets,
        );
        const payload = try json.text(
            json.get(capability, "payload_sha256") orelse return error.InvalidAssets,
        );
        const resume_schema = try json.text(
            json.get(capability, "resume_sha256") orelse return error.InvalidAssets,
        );
        if (std.mem.eql(u8, role, entry.declaration.resource_role) and
            std.mem.eql(u8, payload, try digest(a, entry.payload_schema)) and
            std.mem.eql(u8, resume_schema, try digest(a, entry.resume_schema))) matches += 1;
    }
    if (matches != 1) return error.CapabilityMetadataMismatch;
}

fn fitsDescription(a: std.mem.Allocator, value: json.Value) !bool {
    return json.fits(a, value, json.projection_limits);
}

pub fn sameField(object: json.Value, name: []const u8, expected: []const u8) !void {
    const field = json.get(object, name) orelse return error.InvalidAssets;
    if (field != .string or !std.mem.eql(u8, field.string, expected)) {
        if (std.mem.eql(u8, name, "program_sha256")) return error.ProgramDigestMismatch;
        if (std.mem.eql(u8, name, "program_identity")) return error.ProgramIdentityMismatch;
        if (std.mem.eql(
            u8,
            name,
            "application_assets_sha256",
        )) return error.ApplicationAssetsMismatch;
        if (std.mem.eql(u8, name, "application_id")) return error.ApplicationIdentityMismatch;
        if (std.mem.eql(u8, name, "state_format")) return error.StateFormatMismatch;
        if (std.mem.eql(u8, name, "wire_sha256")) return error.ClientSchemaMismatch;
        if (std.mem.eql(u8, name, "payload_sha256")) return error.CapabilityPayloadMismatch;
        if (std.mem.eql(u8, name, "resume_sha256")) return error.CapabilityResumeMismatch;
        if (std.mem.eql(u8, name, "resource_role")) return error.CapabilityRoleMismatch;
        return error.InvalidAssets;
    }
}

fn expectArtifactChunks(a: std.mem.Allocator, artifact: Artifact) !void {
    var offset: usize = 0;
    while (offset < artifact.bytes.len) {
        const chunk = try artifactChunk(a, artifact, offset, 32768);
        const encoded = chunk.object.get("data").?.string;
        const decoder = std.base64.url_safe_no_pad.Decoder;
        const decoded = try a.alloc(u8, try decoder.calcSizeForSlice(encoded));
        try decoder.decode(decoded, encoded);
        try std.testing.expectEqualSlices(
            u8,
            artifact.bytes[offset..][0..decoded.len],
            decoded,
        );
        offset += decoded.len;
        try std.testing.expectEqual(
            offset,
            try json.decimal(usize, chunk.object.get("next_offset").?),
        );
        try std.testing.expectEqual(
            offset == artifact.bytes.len,
            chunk.object.get("eof").?.bool,
        );
    }
    try std.testing.expectError(
        error.InvalidParams,
        artifactChunk(a, artifact, artifact.bytes.len + 1, 1),
    );
    try std.testing.expectError(error.InvalidParams, artifactChunk(a, artifact, 0, 32769));
}

test "oversized discovery stays bounded and immutable schemas round-trip through chunks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var metadata = json.object();
    try json.put(a, &metadata, "application_id", json.string("large-schema"));
    try json.put(a, &metadata, "application_version", json.string("1"));
    try json.put(a, &metadata, "client_mapping", json.string("agent-client-values/1.1"));
    const padding = try a.alloc(u8, 70 * 1024);
    @memset(padding, 'x');
    var schema = json.object();
    try json.put(a, &schema, "type", json.string("string"));
    try json.put(a, &schema, "description", json.string(padding));
    for ([_][]const u8{
        "input",
        "output",
        "failure",
        "answer",
        "message",
    }) |key| try json.put(a, &metadata, key, schema);
    try json.put(a, &metadata, "capabilities", .{ .array = .init(a) });
    const artifacts = [2]?Artifact{
        try Artifact.freeze(a, metadata, "application"),
        try Artifact.freeze(a, schema, "protocol"),
    };
    const application: Application = .{
        .arena = .init(a),
        .metadata = metadata,
        .manifest = .null,
        .manifest_id = "test",
        .image = .of(""),
        .image_identity = @splat(0),
        .public_metadata = metadata,
        .protocol_schema = schema,
        .schema_artifacts = artifacts,
    };
    const description = try application.describe(a, json.object(), null);
    try std.testing.expect(
        (try json.canonical(a, description)).len < (protocol.Limits{}).inline_bytes,
    );
    try std.testing.expect(json.get(description, "protocol_schema") == null);
    try std.testing.expect(
        json.get(description.object.get("application").?, "metadata_ref") != null,
    );
    for (artifacts) |candidate| {
        try expectArtifactChunks(a, try application.schemaArtifact(candidate.?.sha256));
    }
    try std.testing.expectError(error.ArtifactUnavailable, application.schemaArtifact(@splat(0)));
}

test "discovery budgets the combined description before composing a full batch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]usize{ 128, 11 * 1024 }) |size| {
        var metadata = json.object();
        try json.put(a, &metadata, "application_id", json.string("combined-schema"));
        try json.put(a, &metadata, "application_version", json.string("1"));
        try json.put(a, &metadata, "client_mapping", json.string("agent-client-values/1.1"));
        const padding = try a.alloc(u8, size);
        @memset(padding, 'x');
        var schema = json.object();
        try json.put(a, &schema, "type", json.string("string"));
        try json.put(a, &schema, "description", json.string(padding));
        for ([_][]const u8{
            "input",
            "output",
            "failure",
            "answer",
            "message",
        }) |key| try json.put(a, &metadata, key, schema);
        try json.put(a, &metadata, "capabilities", .{ .array = .init(a) });
        const artifacts = [2]?Artifact{
            try Artifact.freeze(a, metadata, "application"),
            try Artifact.freeze(a, schema, "protocol"),
        };
        for (artifacts) |artifact| try std.testing.expect(
            artifact.?.bytes.len < (protocol.Limits{}).inline_bytes,
        );
        const application: Application = .{
            .arena = .init(a),
            .metadata = metadata,
            .manifest = .null,
            .manifest_id = "test",
            .image = .of(""),
            .image_identity = @splat(0),
            .public_metadata = metadata,
            .protocol_schema = schema,
            .schema_artifacts = artifacts,
        };
        const description = try application.describe(a, json.object(), .{
            .id = "fixed",
            .sha256 = @splat(2),
            .resource_identity = @splat(3),
        });
        try std.testing.expect(
            (try json.canonical(a, description)).len <= (protocol.Limits{}).inline_bytes,
        );
        try std.testing.expectEqual(size == 128, json.get(description, "protocol_schema") != null);
        if (json.get(description, "protocol_schema_ref")) |reference| {
            try std.testing.expectEqualStrings(
                try digest(a, artifacts[1].?.bytes),
                reference.object.get("sha256").?.string,
            );
        }
        // Escaping a maximal string ID also consumes the shared frame budget.
        var id: [128]u8 = @splat(1);
        var replies: std.array_list.Managed(json.Value) = .init(a);
        for (0..16) |i| {
            id[0] = @intCast(i + 1);
            try replies.append(
                try protocol.response(a, json.string(try a.dupe(u8, &id)), description),
            );
        }
        const encoded = try json.canonical(a, .{ .array = replies });
        try std.testing.expect(encoded.len + 1 <= (protocol.Limits{}).frame_bytes);
    }
}

test "nested authored schemas remain available beyond the peer frame depth" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const U1 = union(enum) { value: void };
    const U2 = union(enum) { value: U1 };
    const U3 = union(enum) { value: U2 };
    const U4 = union(enum) { value: U3 };
    const U5 = union(enum) { value: U4 };
    const U6 = union(enum) { value: U5 };
    const U7 = union(enum) { value: U6 };
    const U8 = union(enum) { value: U7 };
    inline for (.{ ????????bool, U8 }) |T| {
        const bytes = &values.schemas.ClientSchema(T).value;
        const schema = (try json.parseAsset(a, bytes, 16 * 1024 * 1024)).value;
        var metadata = json.object();
        try json.put(a, &metadata, "application_id", json.string("deep-schema"));
        try json.put(a, &metadata, "application_version", json.string("1"));
        try json.put(a, &metadata, "client_mapping", json.string("agent-client-values/1.1"));
        for ([_][]const u8{ "input", "output", "failure", "answer", "message" }) |key| {
            var contract = json.object();
            try json.put(a, &contract, "schema_id", json.string("deep.v1"));
            try json.put(a, &contract, "json", schema);
            try json.put(a, &metadata, key, contract);
        }
        try json.put(a, &metadata, "capabilities", .{ .array = .init(a) });
        const encoded = try json.canonical(a, metadata);
        try std.testing.expect(encoded.len < 60 * 1024);
        try std.testing.expectError(error.Capacity, json.parse(a, encoded, .{}));
        _ = try json.parseAsset(a, encoded, 16 * 1024 * 1024);
        const protocol_schema = try @import("schemas.zig").document(a, metadata, .{});
        const artifacts = [2]?Artifact{
            try Artifact.freeze(a, metadata, "application"),
            try Artifact.freeze(a, protocol_schema, "protocol"),
        };
        const app: Application = .{
            .arena = .init(a),
            .metadata = metadata,
            .manifest = .null,
            .manifest_id = "test",
            .image = .of(""),
            .image_identity = @splat(0),
            .public_metadata = metadata,
            .protocol_schema = protocol_schema,
            .schema_artifacts = artifacts,
        };
        const description = try app.describe(a, json.object(), null);
        try std.testing.expect(
            json.get(description.object.get("application").?, "metadata_ref") != null,
        );
        try std.testing.expect(json.get(description, "protocol_schema_ref") != null);
        var replies: std.array_list.Managed(json.Value) = .init(a);
        for (0..16) |i| try replies.append(
            try protocol.response(a, try json.number(a, i), description),
        );
        const wire = try json.frame(a, .{ .array = replies });
        _ = try json.parse(a, wire, .{});
        const chunk = try artifactChunk(a, try app.schemaArtifact(artifacts[0].?.sha256), 0, 32768);
        const text = chunk.object.get("data").?.string;
        const decoded = try a.alloc(
            u8,
            try std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(text),
        );
        try std.base64.url_safe_no_pad.Decoder.decode(decoded, text);
        try std.testing.expectEqualSlices(u8, encoded[0..decoded.len], decoded);
    }
}

fn capabilityMetadata(a: std.mem.Allocator, handlers: registry.Registry) !json.Value {
    var capabilities: std.array_list.Managed(json.Value) = .init(a);
    for (handlers.entries) |entry| {
        var capability = json.object();
        try json.put(a, &capability, "identity", json.string(entry.declaration.identity));
        try json.put(
            a,
            &capability,
            "resource_role",
            json.string(entry.declaration.resource_role),
        );
        try json.put(
            a,
            &capability,
            "payload_sha256",
            json.string(try digest(a, entry.payload_schema)),
        );
        try json.put(
            a,
            &capability,
            "resume_sha256",
            json.string(try digest(a, entry.resume_schema)),
        );
        try capabilities.append(capability);
    }
    for (handlers.entries) |entry| try validateCapability(a, capabilities.items, entry);
    var metadata = json.object();
    try json.put(a, &metadata, "application_id", json.string("many-capabilities"));
    try json.put(a, &metadata, "application_version", json.string("1"));
    try json.put(a, &metadata, "client_mapping", json.string("agent-client-values/1.1"));
    const wire = try values.schemaBytes(u32, a);
    const encoded = try a.alloc(u8, std.base64.url_safe_no_pad.Encoder.calcSize(wire.len));
    var schema = json.object();
    try json.put(a, &schema, "schema_id", json.string("number.v1"));
    try json.put(a, &schema, "wire_sha256", json.string(try digest(a, wire)));
    try json.put(
        a,
        &schema,
        "wire_base64url",
        json.string(std.base64.url_safe_no_pad.Encoder.encode(encoded, wire)),
    );
    try json.put(
        a,
        &schema,
        "json",
        (try json.parseAsset(
            a,
            &values.schemas.ClientSchema(u32).value,
            values.schemas.ClientSchema(u32).value.len,
        )).value,
    );
    for ([_][]const u8{
        "input",
        "output",
        "failure",
        "answer",
        "message",
    }) |key| try json.put(a, &metadata, key, schema);
    try json.put(a, &metadata, "capabilities", .{ .array = capabilities });
    return metadata;
}

fn expectCapabilityDescription(a: std.mem.Allocator, app: Application, count: usize) !void {
    const description = try app.describe(a, json.object(), null);
    try std.testing.expect(try fitsDescription(a, description));
    const projected = description.object.get("application").?;
    if (count == 65) {
        try std.testing.expectEqual(
            count,
            projected.object.get("capabilities").?.array.items.len,
        );
    } else {
        const reference_value = projected.object.get("metadata_ref").?;
        const request = try artifactRequest(blk: {
            var params = json.object();
            try json.put(
                a,
                &params,
                "artifact_id",
                reference_value.object.get("artifact_id").?,
            );
            try json.put(a, &params, "offset", json.string("0"));
            try json.put(a, &params, "length", json.string("32768"));
            break :blk params;
        });
        const artifact = try app.schemaArtifact(request.id);
        const retained = (try json.parseAsset(a, artifact.bytes, artifact.bytes.len)).value;
        try std.testing.expectEqual(
            count,
            retained.object.get("capabilities").?.array.items.len,
        );
    }
    const description_schema = app.protocol_schema.object.get("$defs").?.object.get(
        "describe.result",
    ).?;
    const inline_schema = description_schema.object.get("properties").?.object.get(
        "application",
    ).?.object.get(
        "oneOf",
    ).?.array.items[0];
    const capability_schema = inline_schema.object.get("properties").?.object.get(
        "capabilities",
    ).?;
    try std.testing.expect(capability_schema.object.get("maxItems") == null);
    try std.testing.expectEqualStrings("array", capability_schema.object.get("type").?.string);
    try std.testing.expect(capability_schema.object.get("items") != null);
}

fn expectSnapshotSchema(schema: json.Value) !void {
    const snapshot = schema.object.get("$defs").?.object.get("snapshot").?;
    try std.testing.expect(!snapshot.object.get("additionalProperties").?.bool);
    const properties = snapshot.object.get("properties").?;
    const hint = properties.object.get("repair_hint") orelse return error.MissingRepairHint;
    try std.testing.expectEqualStrings("string", hint.object.get("type").?.string);
    try std.testing.expectEqualStrings("1", hint.object.get("minLength").?.number_string);
    try std.testing.expectEqualStrings("256", hint.object.get("maxLength").?.number_string);
    for (snapshot.object.get("required").?.array.items) |required|
        try std.testing.expect(!std.mem.eql(u8, "repair_hint", required.string));
    const observation = properties.object.get("inference_observation") orelse
        return error.MissingInferenceObservationSchema;
    try std.testing.expectEqualStrings("object", observation.object.get("type").?.string);
    try std.testing.expect(!observation.object.get("additionalProperties").?.bool);
    const counters = observation.object.get("properties").?.object;
    const required = observation.object.get("required").?.array.items;
    try std.testing.expectEqual(3, counters.count());
    try std.testing.expectEqual(3, required.len);
    for ([_][]const u8{
        "admitted_attempts",
        "request_bytes",
        "known_output_tokens",
    }) |name| {
        const counter_schema = counters.get(name) orelse return error.MissingInferenceCounterSchema;
        try std.testing.expectEqualStrings(
            "#/$defs/counter",
            counter_schema.object.get("$ref").?.string,
        );
        var found = false;
        for (required) |field| found = found or std.mem.eql(u8, field.string, name);
        try std.testing.expect(found);
    }
    var observation_required = false;
    for (snapshot.object.get("required").?.array.items) |field|
        observation_required = observation_required or
            std.mem.eql(u8, field.string, "inference_observation");
    try std.testing.expect(observation_required);
}

fn protocolDefinitions(a: std.mem.Allocator) !json.Value {
    var handlers = try registry.Registry.init(a, &.{});
    defer handlers.deinit();
    const metadata = try capabilityMetadata(a, handlers);
    const schema = try @import("schemas.zig").document(a, metadata, .{});
    const artifact = try Artifact.freeze(a, schema, "protocol");
    const frozen = try json.parseAsset(a, artifact.bytes, artifact.bytes.len);
    return frozen.value.object.get("$defs").?;
}

test "discovery defines the result referenced by every method response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const definitions = try protocolDefinitions(arena.allocator());
    inline for (@typeInfo(protocol.Method).@"enum".field_names) |name| {
        const response = definitions.object.get(name ++ ".response").?;
        const result = response.object.get("properties").?.object.get("result").?;
        const ref = result.object.get("$ref").?.string;
        try std.testing.expectEqualStrings("#/$defs/" ++ name ++ ".result", ref);
        try std.testing.expect(definitions.object.contains(name ++ ".result"));
    }
}

test "discovery describes every initialization capability" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const definitions = try protocolDefinitions(arena.allocator());
    const result = definitions.object.get("initialize.result").?;
    const capabilities = result.object.get("properties").?.object.get("capabilities").?;
    const fields = capabilities.object.get("properties").?;
    try std.testing.expect(!capabilities.object.get("additionalProperties").?.bool);
    for ([_][]const u8{
        "task_events",
        "message_input",
        "task_execution",
        "task_reconciliation",
        "placement",
        "semantic_construction",
    }) |name| try std.testing.expect(fields.object.contains(name));
    const required = capabilities.object.get("required").?.array.items;
    try std.testing.expectEqual(fields.object.count(), required.len);
}

test "placement discovery admits overlapping counters and chunks and both notice replies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const definitions = try protocolDefinitions(a);
    const result = definitions.object.get("placement.result").?;
    const alternatives = result.object.get("anyOf").?.array.items;
    const p = @import("placement.zig");
    const Chunk = contracts.Bytes(p.notice_chunk_bytes);
    const shared = json.string("1000");
    try std.testing.expectEqual(1000, try values.fromJson(u64, a, shared));
    try std.testing.expectEqual(3, (try values.fromJson(Chunk, a, shared)).bytes.len);
    const branches = try a.alloc([]const u8, alternatives.len);
    for (branches, alternatives) |*branch, item| branch.* = try json.canonical(a, item);
    inline for (.{
        u64,
        Chunk,
        p.Signed(p.Notice),
        p.Signed(p.NoticeTransfer),
        p.NoticeStageReply,
    }) |T| {
        const bytes = try values.schemas.ClientSchema(T).alloc(a);
        const schema = (try json.parseAsset(a, bytes, bytes.len)).value;
        const expected = try json.canonical(a, schema);
        var matches: usize = 0;
        for (branches) |branch| matches += @intFromBool(std.mem.eql(u8, expected, branch));
        try std.testing.expectEqual(1, matches);
    }
}

test "discovery preserves admitted capability counts in inline and referenced metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Handler = struct {
        fn run(_: registry.Context, value: u32) !u32 {
            return value;
        }
    };
    for ([_]usize{ 65, 513 }) |count| {
        const declarations = try a.alloc(registry.Declaration, count);
        for (declarations, 0..) |*declaration, i| {
            declaration.* = registry.leaf(
                u32,
                u32,
                .{ .identity = "capability", .resource_role = "local" },
                Handler.run,
            );
            declaration.identity = try std.fmt.allocPrint(a, "capability-{d}", .{i});
        }
        var handlers = try registry.Registry.init(a, declarations);
        defer handlers.deinit();
        const metadata = try capabilityMetadata(a, handlers);
        const protocol_schema = try @import("schemas.zig").document(a, metadata, .{});
        try expectSnapshotSchema(protocol_schema);
        const artifacts = [2]?Artifact{
            try Artifact.freeze(a, metadata, "application"),
            try Artifact.freeze(a, protocol_schema, "protocol"),
        };
        const app: Application = .{
            .arena = .init(a),
            .metadata = metadata,
            .manifest = .null,
            .manifest_id = "test",
            .image = .of(""),
            .image_identity = @splat(0),
            .public_metadata = metadata,
            .protocol_schema = protocol_schema,
            .schema_artifacts = artifacts,
        };
        try expectCapabilityDescription(a, app, count);
    }
}

test "discovery matches the complete schema specialization rather than its family name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Handler = struct {
        fn run(_: registry.Context, value: u32) !u32 {
            return value;
        }
    };
    var handlers = try registry.Registry.init(a, &.{
        registry.leaf(u32, u32, .{ .identity = "family", .resource_role = "local" }, Handler.run),
    });
    defer handlers.deinit();
    const entry = handlers.entries[0];
    const exact = (try json.parse(
        a,
        "{\"identity\":\"family\",\"resource_role\":\"local\",\"payload_sha256\":\"\"" ++
            ",\"resume_sha256\":\"\"}",
        .{},
    )).value;
    var matched = exact;
    try json.put(a, &matched, "payload_sha256", json.string(try digest(a, entry.payload_schema)));
    try json.put(a, &matched, "resume_sha256", json.string(try digest(a, entry.resume_schema)));
    var specialized = (try json.parse(a, try json.canonical(a, matched), .{})).value;
    try json.put(
        a,
        &specialized,
        "payload_sha256",
        json.string(try digest(a, try values.schemaBytes(u64, a))),
    );
    try validateCapability(a, &.{ specialized, matched }, entry);
    try validateCapability(a, &.{ matched, specialized }, entry);
    try std.testing.expectError(
        error.CapabilityMetadataMismatch,
        validateCapability(a, &.{specialized}, entry),
    );
    try std.testing.expectError(
        error.CapabilityMetadataMismatch,
        validateCapability(a, &.{ matched, matched }, entry),
    );
    try json.put(a, &matched, "resource_role", json.string("other"));
    try std.testing.expectError(
        error.CapabilityMetadataMismatch,
        validateCapability(a, &.{matched}, entry),
    );
}
