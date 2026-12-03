//! One checked source build owner. It never executes the authored algorithm.
const std = @import("std");
const horos = @import("horos");
const data = @import("horos_data");
const protean = @import("protean");
const records = @import("source_records.zig");
const preflight = @import("source_preflight.zig");
const contracts = @import("protean_contracts");
const kosmos = @import("kosmos");
pub const driver = @import("workspace_driver.zig");
pub const controller = @import("controller_construction.zig");
pub const CandidateDocument = struct {
    version: u32,
    proposal: kosmos.Compiler.RecordProposal,
};

pub const PortInterface = struct {
    identity: contracts.Utf8,
    class: @FieldType(contracts.workspace.Exposure, "class"),
    argument: contracts.Bytes(null),
    observation: contracts.Bytes(null),
    payload: contracts.Bytes(null),
    command: contracts.Bytes(null),
};

pub const Diagnostic = struct {
    phase: enum {
        transport,
        preflight,
        authority,
        compilation,
        interface,
        complete,
        relation,
    } = .transport,
    source: horos.source.Diagnostic = .{},
    code: ?anyerror = null,
};

pub const Built = struct {
    arena: std.heap.ArenaAllocator,
    image: []const u8,
    interface: contracts.tool_construction.Interface,
    ports: []const PortInterface = &.{},
    controller: ?controller.Descriptor = null,
    pub fn deinit(self: *Built) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn encodeSource(a: std.mem.Allocator, module: horos.source.Module) ![]u8 {
    return records.encode(a, module);
}

pub const component_identity = "protean-component-recipe/1";

pub fn buildComponent(a: std.mem.Allocator, catalog_bytes: []const u8, text: []const u8) !Built {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const output = arena.allocator();
    var catalog = try contracts.decodeOwned(
        contracts.tool_construction.Catalog,
        output,
        catalog_bytes,
    );
    defer catalog.deinit();
    const built = try @import("tool_construction.zig").build(output, a, catalog.value, text);
    return .{ .arena = arena, .image = built.image.bytes, .interface = built.interface };
}

/// Describe actual compiled symbols and descriptors. No handwritten type menu
/// is involved in component admission or subsequent workspace execution.
pub fn describeComponents(a: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const json = @import("json.zig");
    const wp = @import("workspace_projection.zig");
    var catalog = try contracts.decodeOwned(contracts.tool_construction.Catalog, a, bytes);
    defer catalog.deinit();
    try @import("tool_construction.zig").validateCatalog(a, catalog.value);
    var description = json.object();
    try json.put(
        a,
        &description,
        "recipe_schema",
        json.string(&contracts.json.ClientSchema(contracts.tool_construction.Recipe).value),
    );
    var components: json.Value = .{ .array = .init(a) };
    for (catalog.value.items) |item| {
        var decoded = try data.component.decode(a, item.object.bytes);
        defer decoded.deinit();
        const program = decoded.object.program;
        var component = json.object();
        try json.put(a, &component, "id", json.string(try a.dupe(u8, item.id.bytes)));
        inline for (.{ "imports", "exports" }) |field| {
            var symbols: json.Value = .{ .array = .init(a) };
            for (@field(decoded.object, field)) |symbol| {
                if (symbol.reference.kind != .function) return error.UnsupportedCatalogInterface;
                const function = program.functions[@intCast(symbol.reference.id)];
                var signature = json.object();
                try json.put(a, &signature, "name", json.string(try a.dupe(u8, symbol.name)));
                var inputs: json.Value = .{ .array = .init(a) };
                for (function.inputs) |slot| {
                    const descriptor = try data.schema.encodeOwned(
                        a,
                        program.schemas,
                        function.layout.slots[@intCast(slot)],
                    );
                    defer a.free(descriptor);
                    try inputs.array.append(try wp.schema(a, descriptor));
                }
                try json.put(a, &signature, "parameters", inputs);
                const descriptor = try data.schema.encodeOwned(a, program.schemas, function.result);
                defer a.free(descriptor);
                try json.put(a, &signature, "result", try wp.schema(a, descriptor));
                try symbols.array.append(signature);
            }
            try json.put(a, &component, field, symbols);
        }
        try components.array.append(component);
    }
    try json.put(a, &description, "components", components);
    return json.canonical(a, description);
}

pub fn example(a: std.mem.Allocator) ![]u8 {
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    return records.encode(a, try horos.source.examples.lexical(&builder));
}

pub fn projectionExample(a: std.mem.Allocator) ![]u8 {
    const wc = contracts.workspace;
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    const input = try contracts.schema(wc.ProjectionInput(u64), &builder);
    const output = try contracts.schema(wc.ProjectionResult(u64), &builder);
    const envelope = try contracts.schema(wc.ProjectionProposal, &builder);
    const reference_schema = try contracts.schema(wc.Ref, &builder);
    const number = try builder.scalar(u64);
    const unit = try builder.scalar(void);
    const entry = try builder.declare(&.{input}, output, &.{}, &.{});
    const argument = try builder.reference(builder.parameter(entry, 0));
    const consumer = try builder.primitive(reference_schema, .field, &.{argument}, 0);
    const value = try builder.primitive(number, .field, &.{argument}, 1);
    const Blocks = contracts.Vector(wc.PresentationBlock, null);
    const blocks = try builder.literal(.{
        .schema = try contracts.schema(Blocks, &builder),
        .bytes = try contracts.encodeOwned(Blocks, builder.allocator(), .{
            .items = &.{.{ .computed = .{} }},
        }),
    });
    const proposal_value = try builder.primitive(envelope, .product, &.{ consumer, blocks }, 0);
    const result = try builder.primitive(output, .product, &.{ proposal_value, value }, 0);
    try builder.define(entry, try builder.pure(result));
    return records.encode(a, builder.module(entry, unit));
}

pub fn runtimeQuery(a: std.mem.Allocator, retention: bool) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const module = if (retention)
        try kosmos.Programs.retentionQuery(arena.allocator())
    else
        try kosmos.Programs.divergenceQuery(arena.allocator());
    return records.encode(a, module);
}

pub fn exampleGuestAnalysis(a: std.mem.Allocator) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    return records.encode(a, try kosmos.Programs.exampleGuestAnalysis(arena.allocator()));
}

pub fn semanticSource(
    a: std.mem.Allocator,
    runtime: []const u8,
    guest: @import("state.zig").Reference,
    section: contracts.workspace.SemanticSection,
    page: contracts.workspace.Page,
    checks: ?*kosmos.Checks,
) !@import("json.zig").Value {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const exported = try exportSource(arena.allocator(), runtime, checks);
    const bundle = exported.source.lowering;
    return switch (section) {
        .summary => blk: {
            const text = try semanticSummary(a, bundle, exported.approved_root, guest);
            defer a.free(text);
            break :blk @import("workspace_projection.zig").page(a, text, page);
        },
        .generic => semanticModulePage(a, bundle.generic.module, page),
        .selected => semanticModulePage(a, bundle.selected.module, page),
        .helper => |index| blk: {
            if (index >= bundle.helpers.len) return error.InvalidReference;
            break :blk semanticModulePage(a, bundle.helpers[index].source.module, page);
        },
        .evidence => blk: {
            const evidence = .{
                .builtin = bundle.evidence,
                .construction = bundle.construction,
                .lineage = bundle.lineage,
            };
            break :blk records.pageRecord(@TypeOf(evidence), a, evidence, page);
        },
        .slice => |selection| blk: {
            var extracted = try horos.source.slice.extract(a, bundle.generic.module, .{
                .entry = selection.function,
                .require_pure = true,
            });
            defer extracted.deinit();
            break :blk semanticModulePage(a, extracted.module(), page);
        },
    };
}

pub fn semanticText(
    a: std.mem.Allocator,
    runtime: []const u8,
    guest: @import("state.zig").Reference,
    section: contracts.workspace.SemanticSection,
    checks: ?*kosmos.Checks,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const exported = try exportSource(scratch, runtime, checks);
    const bundle = exported.source.lowering;
    return switch (section) {
        .summary => a.dupe(u8, try semanticSummary(scratch, bundle, exported.approved_root, guest)),
        .generic => semanticModuleText(a, bundle.generic.module),
        .selected => semanticModuleText(a, bundle.selected.module),
        .helper => |index| blk: {
            if (index >= bundle.helpers.len) return error.InvalidReference;
            break :blk semanticModuleText(a, bundle.helpers[index].source.module);
        },
        .evidence => blk: {
            const evidence = .{
                .builtin = bundle.evidence,
                .construction = bundle.construction,
                .lineage = bundle.lineage,
            };
            break :blk records.serializeRecord(@TypeOf(evidence), a, evidence);
        },
        .slice => |selection| blk: {
            var extracted = try horos.source.slice.extract(scratch, bundle.generic.module, .{
                .entry = selection.function,
                .require_pure = true,
            });
            defer extracted.deinit();
            break :blk semanticModuleText(a, extracted.module());
        },
    };
}

fn semanticModuleText(a: std.mem.Allocator, module: horos.source.Module) ![]u8 {
    return records.serializeRecord(records.Document, a, .{ .version = 1, .module = module });
}

fn exportSource(
    arena: std.mem.Allocator,
    runtime: []const u8,
    checks: ?*kosmos.Checks,
) !kosmos.Compiler.ExportedSource {
    const identity = @import("store.zig").digest(runtime);
    const exported = if (checks) |shared|
        try kosmos.Compiler.exportSourceWithChecks(arena, runtime, identity, .{}, shared)
    else
        try kosmos.Compiler.exportSource(arena, runtime, identity, .{});
    if (exported.source != .lowering) return error.InvalidRuntime;
    return exported;
}

fn semanticModulePage(
    a: std.mem.Allocator,
    module: horos.source.Module,
    page: contracts.workspace.Page,
) !@import("json.zig").Value {
    return records.pageRecord(records.Document, a, .{ .version = 1, .module = module }, page);
}

fn semanticSummary(
    a: std.mem.Allocator,
    bundle: kosmos.Compiler.Lowering,
    approved_root: kosmos.Digest,
    guest: @import("state.zig").Reference,
) ![]u8 {
    const json = @import("json.zig");
    const values = @import("values.zig");
    var result = json.object();
    try json.put(a, &result, "contract", json.string("protean-semantic-source/1"));
    try json.put(a, &result, "root_identity", json.string(
        try a.dupe(u8, &std.fmt.bytesToHex(approved_root, .lower)),
    ));
    try json.put(a, &result, "runtime_identity", json.string(
        try a.dupe(u8, &std.fmt.bytesToHex(bundle.realization, .lower)),
    ));
    inline for (.{ "image", "emitter" }) |field| {
        const id = @field(bundle, field);
        try json.put(
            a,
            &result,
            field,
            json.string(try a.dupe(u8, &std.fmt.bytesToHex(id, .lower))),
        );
    }
    try json.put(a, &result, "guest_image", try values.toJson(@TypeOf(guest), a, guest));
    try json.put(a, &result, "lineage", try records.project(
        @TypeOf(bundle.lineage),
        a,
        bundle.lineage,
    ));
    inline for (.{ "generic", "selected" }) |field| {
        try json.put(a, &result, field, try semanticModuleSummary(a, @field(bundle, field)));
    }
    var helpers: json.Value = .{ .array = .init(a) };
    for (bundle.helpers) |helper| {
        var item = try semanticModuleSummary(a, helper.source);
        try json.put(a, &item, "role", json.string(@tagName(helper.role)));
        try json.put(a, &item, "image", json.string(
            try a.dupe(u8, &std.fmt.bytesToHex(helper.image, .lower)),
        ));
        try helpers.array.append(item);
    }
    try json.put(a, &result, "helpers", helpers);
    inline for (.{
        "requirements",
        "bridge",
        "generic_roles",
        "selected_roles",
        "generic_pure_entries",
        "generic_entries",
        "selected_entries",
        "parameters",
        "anchors",
        "branch_returns",
        "template_entries",
    }) |field| {
        const value = @field(bundle, field);
        try json.put(a, &result, field, try records.project(@TypeOf(value), a, value));
    }
    return json.canonical(a, result);
}

fn semanticModuleSummary(
    a: std.mem.Allocator,
    value: kosmos.Compiler.SourceModule,
) !@import("json.zig").Value {
    const json = @import("json.zig");
    var result = json.object();
    try json.put(a, &result, "digest", json.string(
        try a.dupe(u8, &std.fmt.bytesToHex(value.digest, .lower)),
    ));
    try json.put(a, &result, "functions", try json.number(a, value.module.functions.len));
    try json.put(a, &result, "entry", try json.number(a, value.module.entry));
    try json.put(a, &result, "executable", .{ .bool = true });
    return result;
}

pub const SemanticValue = struct { schema: []u8, value: []u8 };

pub fn semanticModuleValue(
    a: std.mem.Allocator,
    runtime: []const u8,
    selection: contracts.workspace.SemanticModule,
    references: bool,
    checks: ?*kosmos.Checks,
) !SemanticValue {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const exported = (try exportSource(arena.allocator(), runtime, checks)).source.lowering;
    var extracted: ?horos.source.slice.Output = null;
    defer if (extracted) |*owned| owned.deinit();
    const module = switch (selection) {
        .generic => exported.generic.module,
        .selected => exported.selected.module,
        .helper => |index| blk: {
            if (index >= exported.helpers.len) return error.InvalidReference;
            break :blk exported.helpers[index].source.module;
        },
        .slice => |selected| blk: {
            extracted = try horos.source.slice.extract(a, exported.generic.module, .{
                .entry = selected.function,
                .require_pure = true,
            });
            break :blk extracted.?.module();
        },
    };
    if (references) {
        const indexed = try kosmos.Compiler.sourceReferences(arena.allocator(), module);
        const schema = try @import("values.zig").schemaBytes(records.IndexedDocument, a);
        errdefer a.free(schema);
        const value = try contracts.encodeOwned(records.IndexedDocument, a, .{
            .version = 1,
            .module = module,
            .references = indexed,
        });
        return .{ .schema = schema, .value = value };
    }
    const schema = try @import("values.zig").schemaBytes(records.Document, a);
    errdefer a.free(schema);
    const value = try contracts.encodeOwned(records.Document, a, .{
        .version = 1,
        .module = module,
    });
    return .{ .schema = schema, .value = value };
}

/// The exact canonical descriptors come from compiled code, never model claims.
pub fn interfaceOf(
    a: std.mem.Allocator,
    program: data.activation.Program,
) !contracts.tool_construction.Interface {
    const entry = program.functions[@intCast(program.roots.entry)];
    if (entry.inputs.len != 1) return error.InvalidInterface;
    return .{
        .input = .{
            .bytes = try data.schema.encodeOwned(
                a,
                program.schemas,
                entry.layout.slots[@intCast(entry.inputs[0])],
            ),
        },
        .output = .{
            .bytes = try data.schema.encodeOwned(a, program.schemas, program.roots.result),
        },
        .failure = .{
            .bytes = try data.schema.encodeOwned(a, program.schemas, program.roots.failure),
        },
    };
}

pub fn build(
    a: std.mem.Allocator,
    text: []const u8,
    cancellation: ?*const std.atomic.Value(bool),
    diagnostic: *Diagnostic,
) !Built {
    return buildExposed(a, text, &.{}, cancellation, diagnostic);
}

pub fn buildDerived(
    a: std.mem.Allocator,
    text: []const u8,
    exposures: []const contracts.workspace.Exposure,
    cancellation: ?*const std.atomic.Value(bool),
    diagnostic: *Diagnostic,
) !Built {
    diagnostic.* = .{};
    return derivedBody(a, text, exposures, cancellation, diagnostic) catch |err| {
        diagnostic.code = err;
        return err;
    };
}

pub fn requirePure(
    a: std.mem.Allocator,
    kind: @FieldType(@import("workspace_state.zig").ProgramArtifact, "source_kind"),
    source: []const u8,
    image: []const u8,
) !void {
    switch (kind) {
        .source_records => {
            var document = try records.decode(a, source);
            defer document.deinit();
            try requirePureModule(a, document.module);
        },
        .source_derivation => {
            var document = try records.decodeRecord(records.DerivationDocument, a, source);
            defer document.deinit();
            try requirePureModule(a, document.value.candidate);
        },
        .component_recipe => {
            var decoded = try data.program_image.decode(a, image);
            defer decoded.deinit();
            const program = decoded.program;
            if (program.functions[@intCast(program.roots.entry)].effects.len != 0)
                return error.ImpureProjection;
            for (program.effects) |effect| if (effect.external) return error.ImpureProjection;
        },
        .instrument_model, .instrument_snapshot => return error.ImpureProjection,
    }
}

fn requirePureModule(a: std.mem.Allocator, module: horos.source.Module) !void {
    var selected = try horos.source.slice.extract(a, module, .{
        .entry = module.entry,
        .require_pure = true,
    });
    selected.deinit();
}

fn derivedBody(
    a: std.mem.Allocator,
    text: []const u8,
    exposures: []const contracts.workspace.Exposure,
    cancellation: ?*const std.atomic.Value(bool),
    diagnostic: *Diagnostic,
) !Built {
    try canceled(cancellation);
    var document = try records.decodeRecord(records.DerivationDocument, a, text);
    defer document.deinit();
    const value = document.value;
    if (value.version != 1) return error.UnsupportedVersion;
    diagnostic.phase = .preflight;
    try preflight.validate(a, value.original, &diagnostic.source);
    try preflight.validate(a, value.candidate, &diagnostic.source);
    diagnostic.phase = .relation;
    if (!std.meta.eql(value.predecessor, try horos.source.relation.identity(value.original)))
        return error.InvalidRelation;
    const scratch = document.arena.allocator();
    const steps = try scratch.alloc(horos.source.relation.Step, value.steps.len);
    var remaining_bytes: usize = std.math.maxInt(usize);
    for (value.steps, steps) |record, *step| {
        try canceled(cancellation);
        step.* = try horos.source.relation.decodeRecordStep(scratch, record, &remaining_bytes);
    }
    try horos.source.relation.validate(a, value.original, value.candidate, steps, .{});
    try canceled(cancellation);
    const candidate = try records.encode(a, value.candidate);
    defer a.free(candidate);
    return buildBody(a, candidate, exposures, null, cancellation, diagnostic);
}

pub fn inspectConsumer(
    a: std.mem.Allocator,
    text: []const u8,
    derived: bool,
    site: horos.source.consumer.Site,
    page: contracts.workspace.Page,
) !@import("json.zig").Value {
    if (derived) {
        var document = try records.decodeRecord(records.DerivationDocument, a, text);
        defer document.deinit();
        if (document.value.version != 1) return error.UnsupportedVersion;
        return consumerPage(a, document.value.candidate, site, page);
    }
    var document = try records.decode(a, text);
    defer document.deinit();
    return consumerPage(a, document.module, site, page);
}

fn consumerPage(
    a: std.mem.Allocator,
    module: horos.source.Module,
    site: horos.source.consumer.Site,
    page: contracts.workspace.Page,
) !@import("json.zig").Value {
    var inspection = try horos.source.consumer.inspect(a, module, site, .{});
    defer inspection.deinit();
    const Description = struct {
        version: u32,
        subject: [32]u8,
        outcome: @FieldType(horos.source.consumer.Inspection, "outcome"),
    };
    return records.pageRecord(Description, a, .{
        .version = 1,
        .subject = inspection.subject,
        .outcome = inspection.outcome,
    }, page);
}
pub fn buildExposed(
    a: std.mem.Allocator,
    text: []const u8,
    exposures: []const contracts.workspace.Exposure,
    cancellation: ?*const std.atomic.Value(bool),
    diagnostic: *Diagnostic,
) !Built {
    diagnostic.* = .{};
    return buildBody(a, text, exposures, null, cancellation, diagnostic) catch |err| {
        diagnostic.code = err;
        return err;
    };
}

pub fn buildController(
    a: std.mem.Allocator,
    text: []const u8,
    contract: controller.Contract,
    cancellation: ?*const std.atomic.Value(bool),
    diagnostic: *Diagnostic,
) !Built {
    diagnostic.* = .{};
    return buildBody(a, text, &.{}, contract, cancellation, diagnostic) catch |err| {
        diagnostic.code = err;
        return err;
    };
}

fn buildBody(
    a: std.mem.Allocator,
    text: []const u8,
    exposures: []const contracts.workspace.Exposure,
    controller_contract: ?controller.Contract,
    cancellation: ?*const std.atomic.Value(bool),
    diagnostic: *Diagnostic,
) !Built {
    try canceled(cancellation);
    var document = try records.decode(a, text);
    defer document.deinit();
    diagnostic.phase = .preflight;
    try preflight.validate(a, document.module, &diagnostic.source);
    diagnostic.phase = .authority;
    try rejectSemanticBridge(document.module);
    var registry = protean.admission.Registry.init(a);
    defer registry.deinit();
    var controller_generated: ?controller.Generated = if (controller_contract) |contract|
        try controller.generate(a, document.module, contract)
    else
        null;
    defer if (controller_generated) |*g| g.deinit();
    try admitEffects(&registry, document.module, controller_generated);
    var generated: ?driver.Generated = if (exposures.len != 0) try driver.generate(
        a,
        document.module,
        exposures,
    ) else null;
    defer if (generated) |*g| g.deinit();
    const module = if (controller_generated) |g|
        g.module
    else if (generated) |g|
        g.module
    else
        document.module;
    if (controller_generated == null) {
        for (document.module.effects.len..module.effects.len) |id| try registry.classify(id, .read);
    }
    if (generated) |g| try registry.speculate(g.body, g.controls);
    if (controller_generated != null or generated != null)
        try preserveConstructors(a, document.module, module);
    try protean.admission.verify(a, module, &registry);
    try canceled(cancellation);
    diagnostic.phase = .compilation;
    var compiled = try horos.source.lowerObserved(a, module, .{
        .diagnostic = &diagnostic.source,
        .contract = .structural,
    });
    defer compiled.deinit();
    try canceled(cancellation);
    return retainBuilt(
        a,
        module,
        &compiled,
        generated,
        controller_generated,
        cancellation,
        diagnostic,
    );
}

fn retainBuilt(
    a: std.mem.Allocator,
    module: horos.source.Module,
    compiled: *horos.source.Compiled,
    generated: ?driver.Generated,
    controller_generated: ?controller.Generated,
    cancellation: ?*const std.atomic.Value(bool),
    diagnostic: *Diagnostic,
) !Built {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const output = arena.allocator();
    diagnostic.phase = .interface;
    const interface = try interfaceOf(output, compiled.program);
    const ports = try buildPorts(output, module, compiled.program, generated);
    const image = try output.alloc(u8, try data.program_image.encodedLength(compiled.image()));
    _ = try data.program_image.encode(a, compiled.image(), image);
    try canceled(cancellation);
    diagnostic.phase = .complete;
    const descriptor = if (controller_generated) |g| try g.describe(
        output,
        compiled.program,
    ) else null;
    return .{
        .arena = arena,
        .image = image,
        .interface = interface,
        .ports = ports,
        .controller = descriptor,
    };
}

fn admitEffects(
    registry: *protean.admission.Registry,
    module: horos.source.Module,
    controller_generated: ?controller.Generated,
) !void {
    if (controller_generated) |g| {
        try g.register(registry);
    } else for (module.effects, 0..) |effect, id| {
        // Application/private identities are not a public generated-source API.
        // Generated internal effects carry no environmental authority.
        if (std.mem.startsWith(u8, effect.identity, "agent.") or std.mem.startsWith(
            u8,
            effect.identity,
            "protean.",
        )) return error.ForbiddenEffect;
        if (effect.external) return error.UnboundEffect;
        try registry.classify(id, .internal);
    }
}

fn buildPorts(
    output: std.mem.Allocator,
    module: horos.source.Module,
    program: data.activation.Program,
    generated: ?driver.Generated,
) ![]PortInterface {
    const ports = try output.alloc(PortInterface, if (generated) |g| g.ports.len else 0);
    if (generated) |g| for (g.ports, ports) |port, *destination| {
        const effect = for (program.effects) |effect| {
            if (std.mem.eql(u8, effect.identity, port.identity)) break effect;
        } else return error.InvalidDriverInterface;
        destination.* = .{
            .identity = .{ .bytes = try output.dupe(u8, port.identity) },
            .class = port.class,
            .argument = .{
                .bytes = try data.schema.encodeOwned(output, module.schemas, port.argument),
            },
            .observation = .{
                .bytes = try data.schema.encodeOwned(output, module.schemas, port.observation),
            },
            .payload = .{
                .bytes = try data.schema.encodeOwned(
                    output,
                    program.schemas,
                    effect.payload,
                ),
            },
            .command = .{
                .bytes = try data.schema.encodeOwned(
                    output,
                    program.schemas,
                    effect.result,
                ),
            },
        };
    };
    return ports;
}

fn preserveConstructors(
    a: std.mem.Allocator,
    before: horos.source.Module,
    after: horos.source.Module,
) !void {
    const constructors = horos.source.constructor_bindings;
    for (before.values) |value| {
        if (constructors.raw(value) == null) continue;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var work: u64 = std.math.maxInt(u64);
        const old = try constructors.derive(a, arena.allocator(), before, &work);
        const new = try constructors.admit(a, arena.allocator(), after, &work);
        try constructors.validate(before, old, new, .{}, &work);
        return;
    }
}

fn rejectSemanticBridge(module: horos.source.Module) !void {
    for (module.effects) |effect| {
        if (std.mem.startsWith(u8, effect.identity, "kosmos.semantic-service")) {
            return error.ForbiddenEffect;
        }
    }
}

fn canceled(flag: ?*const std.atomic.Value(bool)) !void {
    if (flag) |f| if (f.load(.acquire)) return error.Canceled;
}

test "general source builds through actual checked lowering and rejects private authority" {
    _ = @import("dynamic_values.zig");
    const a = std.testing.allocator;
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    const module = try horos.source.examples.lexical(&builder);
    const text = try records.encode(a, module);
    defer a.free(text);
    var diagnostic: Diagnostic = .{};
    var compiled = try build(a, text, null, &diagnostic);
    defer compiled.deinit();
    try std.testing.expectEqual(.complete, diagnostic.phase);
    var image = try data.program_image.decode(a, compiled.image);
    defer image.deinit();
    _ = try builder.effect(.{
        .identity = "agent.model.invoke.v13",
        .payload = module.failure,
        .result = module.failure,
        .external = false,
    });
    const forged = try records.encode(a, builder.module(module.entry, module.failure));
    defer a.free(forged);
    try std.testing.expectError(error.ForbiddenEffect, build(a, forged, null, &diagnostic));
    try std.testing.expectEqual(.authority, diagnostic.phase);
}

test "source ingestion rejects unused malformed declarations before lowering" {
    const a = std.testing.allocator;
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    const module = try horos.source.examples.lexical(&builder);
    _ = try builder.value(.{ .schema = 0, .expression = .{ .primitive = .{
        .opcode = .field,
        .operands = &.{9999},
        .immediate = 0,
    } } });
    const text = try records.encode(a, builder.module(module.entry, module.failure));
    defer a.free(text);
    var diagnostic: Diagnostic = .{};
    try std.testing.expectError(error.InvalidReference, build(a, text, null, &diagnostic));
    try std.testing.expectEqual(.preflight, diagnostic.phase);
    try std.testing.expectEqual(builder.values.items.len - 1, diagnostic.source.value.?);
    builder.values.items.len -= 1;
    _ = try builder.term(.{ .yield_then = builder.terms.items.len });
    const cyclic = try records.encode(a, builder.module(module.entry, module.failure));
    defer a.free(cyclic);
    try std.testing.expectError(error.InvalidReference, build(a, cyclic, null, &diagnostic));
    try std.testing.expectEqual(.preflight, diagnostic.phase);
}
