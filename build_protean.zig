const std = @import("std");
const QualificationGroups = struct {
    owner: []const []const []const u8,
    realization_owner: []const usize,
    fixed_core: []const usize,
    concurrency: []const usize,
    laws: []const []const []const u8,
    adaptive: []const []const []const u8,
    workspace: []const []const []const u8,
    measured: []const GroupSeconds,
    lanes: []const Lane,
    omitted: []const Omitted,
};
const GroupSeconds = struct { group: []const u8, host: []const u8, cold: u32, warm: u32 };
const Lane = struct { name: []const u8, host: []const u8, groups: []const []const u8 };
const Omitted = struct { host: []const u8, groups: []const []const u8 };
const Graph = struct {
    b: *std.Build,
    optimize: std.lang.Optimize,
    protean: *std.Build.Module,
    horos: *std.Build.Module,
    data: *std.Build.Module,
    contracts: *std.Build.Module,
    gate: *std.Build.Step,
    target: ?std.Build.ResolvedTarget = null,

    fn module(g: Graph, path: []const u8) *std.Build.Module {
        return g.b.createModule(.{
            .root_source_file = g.b.path(path),
            .target = g.target orelse g.b.graph.host,
            .optimize = g.optimize,
            .imports = &.{
                .{ .name = "protean", .module = g.protean },
                .{ .name = "horos", .module = g.horos },
                .{ .name = "horos_data", .module = g.data },
                .{ .name = "protean_contracts", .module = g.contracts },
                .{ .name = "contracts", .module = g.contracts },
            },
        });
    }
    fn helper(g: Graph, name: []const u8) *std.Build.Module {
        return g.module(g.b.fmt("src/{s}.zig", .{name}));
    }
    fn testModule(
        g: Graph,
        step: *std.Build.Step,
        module_value: *std.Build.Module,
    ) *std.Build.Step.Compile {
        return g.testModuleFiltered(step, module_value, &.{});
    }
    fn testModuleFiltered(
        g: Graph,
        step: *std.Build.Step,
        module_value: *std.Build.Module,
        filters: []const []const u8,
    ) *std.Build.Step.Compile {
        const tests = g.compileTests(module_value, filters);
        const run = g.b.addRunArtifact(tests);
        run.has_side_effects = true;
        step.dependOn(&run.step);
        return tests;
    }
    fn compileTests(
        g: Graph,
        module_value: *std.Build.Module,
        filters: []const []const u8,
    ) *std.Build.Step.Compile {
        const tests = g.b.addTest(.{
            .root_module = module_value,
            .filters = filters,
            .use_llvm = if (linuxX86(g.b.graph.host)) g.optimize != .debug else null,
        });
        tests.step.dependOn(g.gate);
        return tests;
    }
    fn testModuleGrouped(
        g: Graph,
        step: *std.Build.Step,
        module_value: *std.Build.Module,
        groups: []const []const []const u8,
        selected: ?usize,
    ) *std.Build.Step.Compile {
        if (selected) |index| return g.testModuleFiltered(step, module_value, groups[index]);
        const tests = g.compileTests(module_value, &.{});
        g.runGrouped(step, tests, groups);
        return tests;
    }
    fn runGrouped(
        g: Graph,
        step: *std.Build.Step,
        tests: *std.Build.Step.Compile,
        groups: []const []const []const u8,
    ) void {
        const run = nodeCommand(g.b);
        run.addArg("node");
        run.addFileArg2(g.b.path("tools/native/qualification_tests.mjs"), .{});
        run.addArtifactArg(tests);
        run.addArg(
            std.json.Stringify.valueAlloc(g.b.allocator, groups, .{}) catch @panic("out of memory"),
        );
        run.has_side_effects = true;
        run.expectExitCode(0);
        step.dependOn(&run.step);
    }
    fn emitter(
        g: Graph,
        name: []const u8,
        module_value: *std.Build.Module,
    ) *std.Build.Step.Compile {
        const executable = g.b.addExecutable(.{
            .name = name,
            .root_module = module_value,
            .use_llvm = if (linuxX86(g.b.graph.host)) g.optimize != .debug else null,
        });
        executable.step.dependOn(g.gate);
        return executable;
    }
};

pub fn build(b: *std.Build) void {
    comptime {
        if (!std.mem.eql(u8, @import("builtin").zig_version_string, "0.17.1"))
            @compileError("Zig 0.17.1 is required");
    }
    var graph: BuildGraph = .{ .b = b };
    graph.configure();
    graph.python_types = pythonTypes(b);
    if (graph.native_enabled) graph.host_kosmos = graph.kosmosDependency(b.graph.host);
    graph.hostModules();
    graph.hostTool();
    graph.admitSource();
    graph.publicModules();
    graph.publishModules();
    graph.adaptiveAssets();
    graph.authoringChecks();
    graph.negativeTests();
    graph.nativeSteps();
    if (graph.native_enabled) graph.nativeBuild() else graph.missingNative();
    graph.pureChecks();
    graph.localQualification();
}

const BuildGraph = struct {
    b: *std.Build,
    groups: QualificationGroups = undefined,
    optimize: std.lang.Optimize = undefined,
    target: std.Build.ResolvedTarget = undefined,
    native_target: std.Build.ResolvedTarget = undefined,
    source: ?std.Build.LazyPath = undefined,
    ahead: ?[]const u8 = null,
    bootstrap_horos: bool = false,
    native_enabled: bool = undefined,
    native_direct: bool = false,
    recovery_probe: ?*std.Build.Step.Compile = null,
    clang_inputs: std.Build.LazyPath = undefined,
    default_musl: bool = undefined,
    realizations: Realizations = undefined,
    host_kosmos: *std.Build.Dependency = undefined,
    sqlite_source: std.Build.LazyPath = undefined,
    adaptive_image: std.Build.LazyPath = undefined,
    adaptive_application: std.Build.LazyPath = undefined,
    study_image: std.Build.LazyPath = undefined,
    study_application: std.Build.LazyPath = undefined,
    study_manifest: std.Build.LazyPath = undefined,
    data: *std.Build.Module = undefined,
    horos: *std.Build.Module = undefined,
    contracts: *std.Build.Module = undefined,
    protean: *std.Build.Module = undefined,
    admission: *std.Build.Module = undefined,
    public_data: *std.Build.Module = undefined,
    public_horos: *std.Build.Module = undefined,
    public_contracts: *std.Build.Module = undefined,
    public_protean: *std.Build.Module = undefined,
    kosmos: *std.Build.Module = undefined,
    native_admission: *std.Build.Module = undefined,
    host_environment: NativeEnvironment = undefined,
    native_data: *std.Build.Module = undefined,
    native_contracts: *std.Build.Module = undefined,
    native_horos: *std.Build.Module = undefined,
    native_protean: *std.Build.Module = undefined,
    native_kosmos: *std.Build.Module = undefined,
    public_environment: *std.Build.Module = undefined,
    checked_kosmos: *std.Build.Module = undefined,
    checked_environment: *std.Build.Module = undefined,
    checked_evaluator: *std.Build.Module = undefined,
    checked_launch: *std.Build.Module = undefined,
    fixture_lane: *std.Build.Module = undefined,
    public_launch: *std.Build.Module = undefined,
    checked_options: *std.Build.Step.Options = undefined,
    native_suite: *std.Build.Module = undefined,
    host_tool: *std.Build.Step.Compile = undefined,
    workspace_peer: *std.Build.Step.Compile = undefined,
    mobility_peer: *std.Build.Step.Compile = undefined,
    source_guard: *std.Build.Step.Run = undefined,
    native_guard: *std.Build.Step.Run = undefined,
    python_types: *std.Build.Step = undefined,
    g: Graph = undefined,
    native_graph: Graph = undefined,
    fast: *std.Build.Step = undefined,
    check: *std.Build.Step = undefined,
    adaptive_image_step: *std.Build.Step = undefined,
    aggregate: *std.Build.Step = undefined,
    native_checks: *std.Build.Step = undefined,
    native_owner_integration: *std.Build.Step = undefined,
    native_owner_support: *std.Build.Step = undefined,
    native_packaged: *std.Build.Step = undefined,
    native_executable: *std.Build.Step = undefined,
    native_consumer: *std.Build.Step = undefined,
    scheduler_benchmark: *std.Build.Step = undefined,
    workspace_checks: *std.Build.Step = undefined,
    workspace_general: *std.Build.Step = undefined,
    adaptive_product: @import("build_native.zig").Product = undefined,

    fn nativeBuild(s: *BuildGraph) void {
        s.nativeSetup();
        s.hostEnvironment();
        s.nativeTargetModules();
        s.configureAheadGenerator();
        s.nativeEnvironmentSetup();
        s.replayCompilers();
        s.workspaceGeneral();
        s.workspaceRuntime();
        s.workspacePeers();
        s.workspaceSemantics();
        s.publishNative();
        const product_supported =
            (s.native_target.result.os.tag == .macos and
                s.native_target.result.cpu.arch == .aarch64) or
            (s.native_target.result.os.tag == .linux and
                s.native_target.result.cpu.arch == .x86_64 and
                s.native_target.result.abi == .musl);
        if (product_supported) {
            s.productBuild();
            s.recurrenceDriver();
            s.hashCheck(s.b.step(
                "check-native-hash",
                "Check the baseline CPU's SHA-256 selection against the software oracle",
            ), s.native_target.query, if (linuxX86(s.native_target)) true else null);
            if (s.native_direct) s.directHashCheck(s.b.step(
                "check-native-direct-hash",
                "Check direct x86-64 SHA-256 dispatch against the software oracle",
            ));
            s.nativeSmoke();
            s.runtimeDiagnostics();
            s.httpsConsumer();
        } else s.unsupportedProduct();
        s.nativeSuite();
        s.nativeOwner();
        s.workspaceRecovery();
        s.scheduler();
        s.startupBenchmark();
        s.adaptiveResponse();
        s.nativeCrash();
    }

    fn configure(s: *BuildGraph) void {
        s.groups = std.json.parseFromSliceLeaky(
            QualificationGroups,
            s.b.allocator,
            @embedFile("tools/native/qualification_groups.json"),
            .{},
        ) catch @panic("invalid qualification test groups");
        s.optimize = s.b.standardOptimizeOption(.{});
        s.target = s.b.standardTargetOptions(.{});
        s.native_enabled = s.b.option(
            bool,
            "native",
            "Enable native Kosmos host modules",
        ) orelse true;
        s.source = s.b.option(
            std.Build.LazyPath,
            "horos-source",
            "Authenticated immutable Horos source copy",
        );
        if (s.source) |root| {
            const path = switch (root) {
                .cwd_relative => |path| path,
                .relative => |rel| if (rel.base == .cwd) rel.sub_path else null,
                else => null,
            };
            if (path) |text| s.source = s.b.graph.cwdRelativePath(s.horosDirectory(text));
        } else if (!s.native_enabled and s.b.pkg_hash.len == 0) {
            const entry = std.Build.package_map.get(s.horosPackage());
            if (entry == null or !entry.?.available) {
                s.source = s.b.path(".protean-native/inputs/horos");
                s.bootstrap_horos = true;
            }
        }
        s.ahead = s.aheadDirectory();
        s.realizations = realizationOptions(s.b);
        s.native_direct = s.b.option(
            bool,
            "native-direct",
            "Use direct Zig code generation for the x86_64-linux-musl native product",
        ) orelse false;
        if (s.native_direct) {
            const musl = s.target.query.isNative() or s.target.result.abi == .musl;
            if (!linuxX86(s.target) or !musl)
                @panic("native-direct requires the x86_64-linux-musl product target");
        }
        s.sqlite_source = s.b.option(
            std.Build.LazyPath,
            "sqlite-source",
            "Authenticated optional native SQLite source",
        ) orelse s.b.path(".protean-native/inputs/sqlite");
    }

    fn horosDirectory(s: *BuildGraph, path: []const u8) []const u8 {
        const b = s.b;
        var components = std.fs.path.componentIterator(path);
        var component = components.last();
        while (component) |part| : (component = components.previous()) {
            if (!std.mem.eql(u8, part.name, "..")) continue;
            b.graph.poisonCache();
            const parent = std.Io.Dir.cwd().realPathFileAlloc(
                b.graph.io,
                part.path,
                b.allocator,
            ) catch |err| std.debug.panic("Horos source directory: {t}", .{err});
            const tail = std.mem.trimStart(u8, path[part.path.len..], std.fs.path.sep_str);
            return b.pathResolve(&.{ parent, tail });
        }
        if (std.fs.path.isAbsolute(path)) return path;
        const cwd = std.process.currentPathAlloc(b.graph.io, b.allocator) catch |err|
            std.debug.panic("Horos source directory: {t}", .{err});
        return b.pathResolve(&.{ cwd, path });
    }

    fn aheadDirectory(s: *BuildGraph) ?[]const u8 {
        const b = s.b;
        const path = b.option(
            []const u8,
            "ahead",
            "Absolute directory of <sha256>.kar roots Kosmos compiles ahead of time",
        ) orelse return null;
        if (!s.native_enabled or !std.fs.path.isAbsolute(path)) return path;
        var components = std.fs.path.componentIterator(path);
        while (components.next()) |part| {
            if (!std.mem.eql(u8, part.name, "..")) continue;
            b.graph.poisonCache();
            return std.Io.Dir.realPathFileAbsoluteAlloc(b.graph.io, path, b.allocator) catch |err|
                std.debug.panic("ahead directory: {t}", .{err});
        }
        b.dependOnDirectoryContents(b.graph.cwdRelativePath(path));
        return path;
    }

    fn kosmosDependency(s: *BuildGraph, target: std.Build.ResolvedTarget) *std.Build.Dependency {
        const dep = s.b.dependency("kosmos", .{
            .target = target,
            .optimize = s.optimize,
            .@"horos-source" = s.source,
            .ahead = s.ahead,
        });
        s.isolateHorosSnapshot(dep);
        return dep;
    }

    fn configureAheadGenerator(s: *BuildGraph) void {
        const direct = s.b.option(
            bool,
            "direct-ahead-generator",
            "Use x86-64 direct code generation for the Linux host table generator",
        ) orelse false;
        if (!direct) return;
        if (!linuxX86(s.b.graph.host) or s.ahead == null or s.optimize != .safe)
            @panic("direct-ahead-generator needs a Linux x86-64 host and safe ahead build");
        const registry = s.native_kosmos.import_table.get("ahead_registry").?;
        for (registry.import_table.values()) |entry| {
            const index = entry.root_source_file.?.generated.index;
            const producer = s.b.graph.generated_files.items[@backingInt(index)];
            const generator = producer.cast(std.Build.Step.Run).?.producer.?;
            std.debug.assert(std.mem.eql(u8, generator.name, "ahead-generate"));
            generator.use_llvm = false;
        }
    }

    fn isolateHorosSnapshot(s: *BuildGraph, dep: *std.Build.Dependency) void {
        const index = dep.module("horos").root_source_file.?.generated.index;
        const data = dep.module("horos_data").root_source_file.?.generated;
        std.debug.assert(data.index == index);
        const producer = s.b.graph.generated_files.items[@backingInt(index)];
        const extract = producer.cast(std.Build.Step.Run).?;
        for (extract.argv.items) |arg| {
            if (arg != .output_directory) continue;
            if (arg.output_directory.generated_file != index) continue;
            arg.output_directory.basename = s.b.fmt("horos-{d}", .{@backingInt(index)});
            return;
        }
        @panic("Missing Kosmos Horos snapshot output");
    }

    fn horosModules(s: *BuildGraph, target: std.Build.ResolvedTarget) struct {
        compiler: *std.Build.Module,
        data: *std.Build.Module,
    } {
        if (s.native_enabled or s.source == null) {
            const dep = if (s.native_enabled)
                s.kosmosDependency(target)
            else
                s.b.dependency("horos", .{ .target = target, .optimize = s.optimize });
            return .{ .compiler = dep.module("horos"), .data = dep.module("horos_data") };
        }
        const root = s.source.?;
        const data = s.b.createModule(.{
            .root_source_file = root.path(s.b, "src/data/root.zig"),
            .target = target,
            .optimize = s.optimize,
        });
        return .{ .compiler = s.b.createModule(.{
            .root_source_file = root.path(s.b, "src/root.zig"),
            .target = target,
            .optimize = s.optimize,
            .imports = &.{.{ .name = "horos_data", .module = data }},
        }), .data = data };
    }

    fn hostModules(s: *BuildGraph) void {
        const modules = s.horosModules(s.b.graph.host);
        s.data = modules.data;
        s.horos = modules.compiler;
        s.contracts = s.b.createModule(.{
            .root_source_file = s.b.path("src/contracts.zig"),
            .target = s.b.graph.host,
            .optimize = s.optimize,
            .imports = &.{.{ .name = "horos_data", .module = s.data }},
        });
        s.protean = s.b.createModule(.{
            .root_source_file = s.b.path("src/protean.zig"),
            .target = s.b.graph.host,
            .optimize = s.optimize,
            .imports = &.{
                .{ .name = "horos", .module = s.horos },
                .{ .name = "horos_data", .module = s.data },
                .{ .name = "protean_contracts", .module = s.contracts },
            },
        });
    }

    fn hostTool(s: *BuildGraph) void {
        s.host_tool = s.b.addExecutable(.{
            .name = "protean-native-build",
            .root_module = s.b.createModule(.{
                .root_source_file = s.b.path("tools/native/build_entry.zig"),
                .target = s.b.graph.host,
                .optimize = .safe,
                .imports = &.{.{
                    .name = "hash_abi",
                    .module = s.b.createModule(.{
                        .root_source_file = s.b.path("runtime/native/hash_abi.zig"),
                        .target = s.b.graph.host,
                        .optimize = .safe,
                    }),
                }},
            }),
            .use_llvm = if (linuxX86(s.b.graph.host)) false else null,
        });
        const build_hash = s.b.addLibrary(.{
            .name = "protean-build-hash",
            .linkage = .static,
            .root_module = s.b.createModule(.{
                .root_source_file = s.b.path("runtime/native/hash.zig"),
                .target = s.b.graph.host,
                .optimize = .safe,
            }),
            .use_llvm = !s.native_direct or !linuxX86(s.b.graph.host),
        });
        const host_hash = build_hash.root_module;
        linkAcceleratedHash(s.b, host_hash, s.b.graph.host, .safe, build_hash.use_llvm);
        s.host_tool.root_module.linkLibrary(build_hash);
    }

    fn horosPackage(s: *BuildGraph) []const u8 {
        return manifestHoros(if (s.native_enabled) s.host_kosmos.builder else s.b);
    }

    fn manifestHoros(owner: *std.Build) []const u8 {
        for (owner.available_deps) |dep| {
            if (std.mem.eql(u8, dep[0], "horos")) return dep[1];
        }
        @panic("missing Horos dependency");
    }

    fn horosRoot(s: *BuildGraph) std.Build.LazyPath {
        return s.horos.root_source_file.?.dirname().dirname();
    }

    fn admitSource(s: *BuildGraph) void {
        s.source_guard = s.b.addRunArtifact(s.host_tool);
        if (s.bootstrap_horos) {
            const setup = s.b.addRunArtifact(s.host_tool);
            setup.setCwd(s.b.path("."));
            setup.addArgs(&.{
                "setup",
                "conformance/protean/dependencies.lock.json",
                "conformance/protean/native-dependencies.lock.json",
                ".protean-native/inputs",
            });
            setup.addFileArg2(.zig_exe, .{ .make_absolute = true });
            setup.addArg("--authoring-only");
            if (s.b.graph.system_package_mode) setup.addArg("--offline");
            setup.has_side_effects = true;
            setup.expectExitCode(0);
            s.source_guard.step.dependOn(&setup.step);
        }
        s.source_guard.addArg("verify-horos");
        s.source_guard.addFileArg2(s.b.path("conformance/protean/dependencies.lock.json"), .{});
        const hash = s.horosPackage();
        const root = s.source orelse s.b.graph.cwdRelativePath(
            std.Build.package_map.get(hash).?.build_root,
        );
        s.source_guard.addDirectoryArg2(root, .{ .make_absolute = true });
        s.source_guard.addArg(if (s.source != null) "source" else "package");
        s.source_guard.addArg(hash);
        s.source_guard.addArg(manifestHoros(s.b));
        if (s.native_enabled) s.source_guard.addFileArg2(
            s.host_kosmos.path("src/semantic_packaged.zig"),
            .{},
        );
        s.source_guard.has_side_effects = true;
        s.source_guard.expectExitCode(0);
        // Module consumers do not select this package's artifact steps. Carry the
        // authentication prerequisite in their module graph, without runtime code.
        const admission_files = s.b.addWriteFiles();
        admission_files.step.dependOn(&s.source_guard.step);
        s.admission = s.b.createModule(.{
            .root_source_file = admission_files.add("protean_dependency_admission.zig", ""),
        });
        s.protean.addImport("_protean_dependency_admission", s.admission);
        s.contracts.addImport("_protean_dependency_admission", s.admission);
        if (s.source != null and !s.native_enabled) {
            // These override modules are constructed by Protean, not upstream modules.
            s.horos.addImport("_protean_dependency_admission", s.admission);
            s.data.addImport("_protean_dependency_admission", s.admission);
        }
    }

    fn publicModules(s: *BuildGraph) void {
        const host_target = s.target.query.isNative();
        // Emitters and native checks use the host graph above. Exported modules
        // independently honor a consumer's requested target.
        if (host_target) {
            s.public_data = s.data;
            s.public_horos = s.horos;
        } else {
            const modules = s.horosModules(s.target);
            s.public_data = modules.data;
            s.public_horos = modules.compiler;
        }
        s.public_contracts = if (host_target) s.contracts else s.b.createModule(.{
            .root_source_file = s.b.path("src/contracts.zig"),
            .target = s.target,
            .optimize = s.optimize,
            .imports = &.{.{ .name = "horos_data", .module = s.public_data }},
        });
        s.public_protean = if (host_target) s.protean else s.b.createModule(.{
            .root_source_file = s.b.path("src/protean.zig"),
            .target = s.target,
            .optimize = s.optimize,
            .imports = &.{
                .{ .name = "horos", .module = s.public_horos },
                .{ .name = "horos_data", .module = s.public_data },
                .{ .name = "protean_contracts", .module = s.public_contracts },
            },
        });
        if (!host_target) {
            s.public_protean.addImport("_protean_dependency_admission", s.admission);
            s.public_contracts.addImport("_protean_dependency_admission", s.admission);
            if (s.source != null and !s.native_enabled) {
                s.public_horos.addImport("_protean_dependency_admission", s.admission);
                s.public_data.addImport("_protean_dependency_admission", s.admission);
            }
        }
    }

    fn publishModules(s: *BuildGraph) void {
        s.b.modules.put(
            s.b.allocator,
            s.b.dupe("horos"),
            s.public_horos,
        ) catch @panic(
            "out of memory",
        );
        s.b.modules.put(
            s.b.allocator,
            s.b.dupe("horos_data"),
            s.public_data,
        ) catch @panic(
            "out of memory",
        );
        s.b.modules.put(
            s.b.allocator,
            s.b.dupe("protean_contracts"),
            s.public_contracts,
        ) catch @panic("out of memory");
        s.b.modules.put(
            s.b.allocator,
            s.b.dupe("protean"),
            s.public_protean,
        ) catch @panic(
            "out of memory",
        );
        s.b.modules.put(
            s.b.allocator,
            s.b.dupe("protean_host_authoring"),
            s.protean,
        ) catch @panic("out of memory");
        s.b.modules.put(
            s.b.allocator,
            s.b.dupe("horos_host_authoring"),
            s.horos,
        ) catch @panic("out of memory");
        s.b.modules.put(
            s.b.allocator,
            s.b.dupe("horos_data_host"),
            s.data,
        ) catch @panic(
            "out of memory",
        );
        s.b.modules.put(
            s.b.allocator,
            s.b.dupe("protean_contracts_host"),
            s.contracts,
        ) catch @panic("out of memory");
        s.g = .{
            .b = s.b,
            .optimize = s.optimize,
            .protean = s.protean,
            .horos = s.horos,
            .data = s.data,
            .contracts = s.contracts,
            .gate = &s.source_guard.step,
        };
    }

    fn adaptiveAssets(s: *BuildGraph) void {
        s.check = s.b.step("protean-authoring-tests", "Check retained authoring contracts");
        const adaptive_types = s.g.module("examples/adaptive/types.zig");
        const adaptive_definition = s.g.module("examples/adaptive/definition.zig");
        adaptive_definition.addImport("application_types", adaptive_types);
        const emitter_module = s.g.module("tools/native/emit.zig");
        emitter_module.addImport(
            "construction",
            s.g.module("runtime/native/program_construction.zig"),
        );
        emitter_module.addImport("definition", adaptive_definition);
        emitter_module.addImport("application_types", adaptive_types);
        const study = s.g.module("tools/evaluation/interface_repair_emit.zig");
        study.addImport("emitter", emitter_module);
        study.addImport("definition", adaptive_definition);
        study.addImport("application_types", adaptive_types);
        const study_emitter = s.g.emitter("protean-study-assets", study);
        if (linuxX86(s.b.graph.host)) study_emitter.use_llvm = false;
        const study_assets = s.b.addRunArtifact(study_emitter);
        s.study_image = study_assets.addOutputFileArg2("program.bpi3", .{});
        s.study_application = study_assets.addOutputFileArg2("application.json", .{});
        const adaptive_emitter = s.g.emitter("protean-assets", emitter_module);
        // Match the public builder's backend for this build-time authoring tool.
        // The emitted image is independently compared with the installed product.
        if (linuxX86(s.b.graph.host)) adaptive_emitter.use_llvm = false;
        const adaptive_assets = s.b.addRunArtifact(adaptive_emitter);
        s.adaptive_image = adaptive_assets.addOutputFileArg2("program.bpi3", .{});
        s.adaptive_application = adaptive_assets.addOutputFileArg2("application.json", .{});
        s.check.dependOn(&adaptive_assets.step);
        s.adaptive_image_step = s.b.step(
            "protean-image",
            "Emit the adaptive Horos program and ordinary contracts",
        );
        s.adaptive_image_step.dependOn(
            &s.b.addInstallFileWithDir(
                s.adaptive_image,
                .prefix,
                "protean/adaptive/program.bpi3",
            ).step,
        );
        s.adaptive_image_step.dependOn(
            &s.b.addInstallFileWithDir(
                s.adaptive_application,
                .prefix,
                "protean/adaptive/application.json",
            ).step,
        );
    }

    fn authoringChecks(s: *BuildGraph) void {
        s.aggregate = s.b.step(
            "check-protean",
            "Check authoring and pure contracts without Kosmos",
        );
        const lint = s.b.step(
            "lint",
            "Check formatting, the Zig source inventory and the SHA-256 entry point",
        );
        const format_check = s.b.addRunFile(.zig_exe);
        format_check.addArgs(&.{
            "fmt",
            "--check",
            "build.zig",
            "build_protean.zig",
            "build_native.zig",
            "src",
            "runtime/native",
            "tools/native",
            "tools/evaluation",
            "tools/tiger_style.zig",
            "examples/adaptive",
            "test/protean",
            "test/protean/https_probe.zig",
            "test/consumers/adaptive",
            "test/authoring_tests.zig",
        });
        lint.dependOn(&format_check.step);
        lint.dependOn(&s.b.addSystemCommand(&.{ "sh", "tools/check_zig_paths.sh" }).step);
        lint.dependOn(&s.b.addSystemCommand(&.{ "sh", "tools/check_turn_writers.sh" }).step);
        lint.dependOn(&s.b.addSystemCommand(&.{ "sh", "tools/check_cut_causes.sh" }).step);
        lint.dependOn(&s.b.addSystemCommand(&.{ "sh", "tools/check_kosmos_calls.sh" }).step);
        s.sha256Entry(lint);
        s.fast = s.b.step("check", "Run focused authoring and bundled Clang checks");
        s.fast.dependOn(lint);
        s.check.dependOn(s.fast);
        const workspace_values = s.b.step(
            "check-workspace-values",
            "Check runtime-schema workspace value projection",
        );
        const source_records = s.b.step(
            "check-source-records",
            "Check the model-facing Horos source-record transport",
        );
        const program_construction = s.b.step(
            "check-program-construction",
            "Check untrusted general source construction",
        );
        workspace_values.dependOn(program_construction);
        source_records.dependOn(program_construction);
        s.check.dependOn(program_construction);
        const admitted = s.g.module("test/protean/admission.zig");
        admitted.addImport("admission", s.g.helper("admission"));
        const dialogue = s.g.module("test/protean/dialogue_probe.zig");
        dialogue.addImport("interaction", s.g.helper("interaction"));
        const authoring_tests = [_]*std.Build.Step.Compile{
            s.g.testModule(s.fast, s.g.module("test/authoring_tests.zig")),
            s.g.testModule(s.check, s.g.module("src/test_root.zig")),
            s.g.testModule(
                program_construction,
                s.g.module("runtime/native/program_construction.zig"),
            ),
            s.g.testModule(s.check, admitted),
            s.g.testModule(s.check, dialogue),
        };
        if (linuxX86(s.b.graph.host)) {
            for (authoring_tests) |tests| tests.use_llvm = false;
        }
    }

    fn sha256Entry(s: *BuildGraph, lint: *std.Build.Step) void {
        const module = s.b.createModule(.{
            .root_source_file = s.b.path("tools/native/sha256_entry.zig"),
            .target = s.b.graph.host,
            .optimize = .debug,
        });
        const use_llvm: ?bool = if (linuxX86(s.b.graph.host)) false else null;
        const audit = s.b.addRunArtifact(s.b.addExecutable(.{
            .name = "protean-sha256-entry",
            .root_module = module,
            .use_llvm = use_llvm,
        }));
        audit.setCwd(s.b.path("."));
        audit.addFileArg2(s.b.path("repo_zig_paths.txt"), .{});
        audit.has_side_effects = true;
        audit.expectExitCode(0);
        lint.dependOn(&audit.step);
        const tests = s.b.addRunArtifact(s.b.addTest(.{
            .root_module = module,
            .use_llvm = use_llvm,
        }));
        tests.has_side_effects = true;
        lint.dependOn(&tests.step);
    }

    fn negativeTests(s: *BuildGraph) void {
        inline for (.{
            .{ "model_runtime_callback", "Protean model declaration has unknown field 'execute'" },
            .{
                "model_unsupported_codec",
                "Protean model codec is unsupported for 'value': []const u8",
            },
            .{
                "model_unknown_parameter",
                "protean model parameters contain unsupported field 'provider_magic'",
            },
            .{ "model_unknown_field", "protean.model unknown source field 'paramters'" },
            .{
                "model_noncanonical_temperature",
                "protean model temperature must be a canonical decimal from 0 through 2",
            },
            .{ "prompt_unknown_field", "protean.prompt.literal unknown source field 'contents'" },
            .{ "skill_unknown_field", "protean.skill unknown source field 'actons'" },
            .{ "contract_identity_equality", "compare identity with ==" },
        }) |negative| {
            const rejected = s.b.addTest(.{
                .root_module = s.g.module("test/protean/" ++ negative[0] ++ ".zig"),
            });
            rejected.expect_errors = .{ .contains = negative[1] };
            rejected.step.dependOn(s.g.gate);
            const step = if (comptime std.mem.eql(u8, negative[0], "model_runtime_callback"))
                s.fast
            else
                s.check;
            step.dependOn(&rejected.step);
        }
        for ([_][]const u8{ "decode recursive", "encode recursive" }) |filter| {
            const root = s.g.module("test/protean/recursive_client_values.zig");
            root.addImport("values", s.g.module("runtime/native/values.zig"));
            const rejected = s.b.addTest(.{ .root_module = root, .filters = &.{filter} });
            rejected.expect_errors = .{ .contains = "dependency loop with length 2" };
            rejected.step.dependOn(s.g.gate);
            s.check.dependOn(&rejected.step);
        }
        const helper_tests = s.b.addTest(.{ .root_module = s.host_tool.root_module });
        const helper_tests_run = s.b.addRunArtifact(helper_tests);
        helper_tests_run.has_side_effects = true;
        s.check.dependOn(&helper_tests_run.step);
    }

    fn nativeSteps(s: *BuildGraph) void {
        s.native_checks = s.b.step(
            "check-native",
            "Check native and custody contracts against the selected Kosmos",
        );
        const native_product = s.b.step(
            "check-native-product",
            "Qualify the native adaptive application on the selected supported platform",
        );
        const native_owner = s.b.step(
            "check-native-owner",
            "Qualify native owner, context, and recovery contracts",
        );
        s.native_owner_integration = s.b.step(
            "check-native-owner-integration",
            "Qualify native task and occurrence ownership",
        );
        s.native_owner_support = s.b.step(
            "check-native-owner-support",
            "Qualify native unit, context, and crash recovery contracts",
        );
        native_owner.dependOn(s.native_owner_integration);
        native_owner.dependOn(s.native_owner_support);
        s.native_packaged = s.b.step(
            "check-native-packaged",
            "Qualify the packaged adaptive executable and HTTPS isolation",
        );
        s.native_executable = s.b.step(
            "check-native-executable",
            "Qualify the packaged adaptive executable and process isolation",
        );
        s.native_consumer = s.b.step(
            "check-native-https",
            "Check native HTTPS against an independent endpoint",
        );
        s.scheduler_benchmark = s.b.step(
            "bench-native-scheduler",
            "Measure idle Service scans with a held worker",
        );
        s.native_checks.dependOn(native_product);
        native_product.dependOn(native_owner);
        native_product.dependOn(s.native_packaged);
        s.native_packaged.dependOn(s.native_consumer);
        s.native_packaged.dependOn(s.native_executable);
    }

    fn nativeSetup(s: *BuildGraph) void {
        s.kosmos = s.host_kosmos.module("kosmos");
        s.native_guard = s.b.addRunArtifact(s.host_tool);
        s.native_guard.addArg("verify-native");
        s.native_guard.addFileArg2(s.b.path("conformance/protean/dependencies.lock.json"), .{});
        s.native_guard.addDirectoryArg2(s.host_kosmos.path(""), .{ .make_absolute = true });
        s.native_guard.addDirectoryArg2(s.sqlite_source, .{ .make_absolute = true });
        s.native_guard.addFileArg2(
            s.b.path("conformance/protean/native-dependencies.lock.json"),
            .{},
        );
        s.native_guard.has_side_effects = true;
        s.native_guard.expectExitCode(0);
        s.native_guard.step.dependOn(&s.source_guard.step);
        s.native_graph = s.g;
        s.native_graph.gate = &s.native_guard.step;
        const native_admission_files = s.b.addWriteFiles();
        native_admission_files.step.dependOn(&s.native_guard.step);
        s.native_admission = s.b.createModule(.{
            .root_source_file = native_admission_files.add("native_dependency_admission.zig", ""),
        });
    }

    fn hostEnvironment(s: *BuildGraph) void {
        s.host_environment = nativeEnvironment(
            s.host_tool,
            s.b.graph.host,
            s.optimize,
            s.kosmos,
            s.data,
            s.contracts,
            s.horos,
            s.protean,
            s.native_admission,
            s.native_direct and linuxX86(s.b.graph.host),
            s.sqlite_source,
            &s.native_guard.step,
            s.realizations,
        );
        // Host-default Linux packaging selects musl. Explicit unsupported target
        // requests are rejected by the public helper before creating emitters.
    }

    fn nativeTargetModules(s: *BuildGraph) void {
        s.default_musl = s.target.query.isNative() and linuxX86(s.target);
        s.native_target = if (s.default_musl) s.b.resolveTargetQuery(.{
            .cpu_arch = .x86_64,
            .os_tag = .linux,
            .abi = .musl,
        }) else s.target;
        if (s.native_target.query.os_tag == null and s.native_target.result.os.tag == .macos) {
            const core = "/System/Library/CoreServices/";
            const platform = core ++ ".SystemVersionPlatform.plist";
            s.b.dependOnFileContents(s.b.graph.cwdRelativePath(core ++ "SystemVersion.plist"));
            if (std.Io.Dir.accessAbsolute(s.b.graph.io, platform, .{ .read = true })) {
                s.b.dependOnFileContents(s.b.graph.cwdRelativePath(platform));
            } else |_| s.b.graph.poisonCache();
        }
        const dep = if (!s.default_musl and s.target.query.isNative())
            s.host_kosmos
        else
            s.kosmosDependency(s.native_target);
        s.native_kosmos = dep.module("kosmos");
        s.native_data = dep.module("horos_data");
        s.native_horos = dep.module("horos");
        s.native_contracts = if (!s.default_musl) s.public_contracts else s.b.createModule(.{
            .root_source_file = s.b.path("src/contracts.zig"),
            .target = s.native_target,
            .optimize = s.optimize,
            .imports = &.{.{ .name = "horos_data", .module = s.native_data }},
        });
        s.native_protean = if (!s.default_musl) s.public_protean else s.b.createModule(.{
            .root_source_file = s.b.path("src/protean.zig"),
            .target = s.native_target,
            .optimize = s.optimize,
            .imports = &.{
                .{ .name = "horos", .module = s.native_horos },
                .{ .name = "horos_data", .module = s.native_data },
                .{ .name = "protean_contracts", .module = s.native_contracts },
            },
        });
    }

    fn replayCompilers(s: *BuildGraph) void {
        const mac = s.replayCompiler(.aarch64, .macos, .none);
        const linux = s.replayCompiler(.x86_64, .linux, .musl);
        const host = s.host_environment.module;
        for ([_]*std.Build.Module{ host, s.public_environment }) |module| {
            const package = if (module == host) s.kosmos else s.native_kosmos;
            module.addImport("compiler_local", package.import_table.get("compiler_options").?);
            module.addImport("compiler_macos", mac);
            module.addImport("compiler_linux", linux);
            if (host == s.public_environment) break;
        }
    }

    fn replayCompiler(
        s: *BuildGraph,
        arch: std.Target.Cpu.Arch,
        os: std.Target.Os.Tag,
        abi: std.Target.Abi,
    ) *std.Build.Module {
        for ([_]*std.Build.Module{ s.native_kosmos, s.kosmos }) |package| {
            const target = package.resolved_target.?.result;
            if (target.cpu.arch == arch and target.os.tag == os and target.abi == abi)
                return package.import_table.get("compiler_options").?;
        }
        const target = s.b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = os, .abi = abi });
        return s.kosmosDependency(target).module("kosmos").import_table.get("compiler_options").?;
    }

    fn nativeEnvironmentSetup(s: *BuildGraph) void {
        const host_target = !s.default_musl and s.target.query.isNative();
        const public = if (host_target) s.host_environment else nativeEnvironment(
            s.host_tool,
            s.native_target,
            s.optimize,
            s.native_kosmos,
            s.native_data,
            s.native_contracts,
            s.native_horos,
            s.native_protean,
            s.native_admission,
            s.native_direct,
            s.sqlite_source,
            &s.native_guard.step,
            s.realizations,
        );
        s.public_environment = public.module;
        s.public_launch = public.launch;
        s.clang_inputs = public.clang_inputs;
        // Executed native checks use the delivered ABI when it runs on this
        // host. This also shares its C library instead of compiling a GNU-only
        // SQLite copy solely for tests of a musl product.
        const native_on_host =
            s.native_target.result.cpu.arch == s.b.graph.host.result.cpu.arch and
            s.native_target.result.os.tag == s.b.graph.host.result.os.tag;
        if (native_on_host) {
            s.native_graph.target = s.native_target;
            s.native_graph.protean = s.native_protean;
            s.native_graph.horos = s.native_horos;
            s.native_graph.data = s.native_data;
            s.native_graph.contracts = s.native_contracts;
        }
        s.checked_kosmos = if (native_on_host) s.native_kosmos else s.kosmos;
        const checked = if (native_on_host) public else s.host_environment;
        s.checked_environment = checked.module;
        s.checked_evaluator = checked.evaluator;
        s.checked_launch = checked.launch;
        s.checked_options = checked.options;
        const lane = s.b.addOptions();
        lane.addOption(TestRealization, "realization", s.realizations.tests);
        s.fixture_lane = lane.createModule();
    }

    fn workspaceGeneral(s: *BuildGraph) void {
        const workspace_programs = s.native_graph.module("test/protean/workspace_programs.zig");
        // Execute generated programs in the requested optimization mode.
        // These roots instantiate the evaluator as well as test orchestration.
        workspace_programs.strip = s.optimize != .debug;
        workspace_programs.addImport("kosmos", s.checked_kosmos);
        workspace_programs.addImport("protean_native", s.checked_environment);
        workspace_programs.addImport("fixture_lane", s.fixture_lane);
        s.workspace_checks = s.b.step(
            "check-workspace-programs",
            "Execute general source-record programs through native Kosmos",
        );
        s.workspace_general = s.b.step(
            "check-workspace-general",
            "Qualify workspace execution, inputs and provenance",
        );
        const workspace_group = s.b.option(
            enum { execution, retention, history },
            "workspace-group",
            "Select independent workspace qualification cases (default: all)",
        );
        const groups = if (workspace_group) |group| switch (group) {
            .execution => s.groups.workspace[0..3],
            .retention => s.groups.workspace[3..4],
            .history => s.groups.workspace[4..5],
        } else s.groups.workspace;
        var filters: std.ArrayList([]const u8) = .empty;
        if (workspace_group != null) {
            for (groups) |group| filters.appendSlice(s.b.allocator, group) catch
                @panic("out of memory");
        }
        const workspace_general_tests = s.native_graph.compileTests(
            workspace_programs,
            filters.items,
        );
        s.native_graph.runGrouped(s.workspace_general, workspace_general_tests, groups);
        if (workspace_group != null and linuxX86(s.b.graph.host))
            workspace_general_tests.use_llvm = false;
        s.b.step("build-workspace-general-check", "Build the retained workspace test executable")
            .dependOn(&s.b.addInstallArtifact(workspace_general_tests, .{
            .dest_dir = .{ .override = .{ .custom = "verification" } },
            .dest_sub_path = "workspace-general",
        }).step);
    }

    fn workspaceRuntime(s: *BuildGraph) void {
        const workspace_runtime_module = s.native_graph.module(
            "test/protean/workspace_runtime.zig",
        );
        workspace_runtime_module.strip = s.optimize != .debug;
        workspace_runtime_module.addImport("kosmos", s.checked_kosmos);
        workspace_runtime_module.addImport("protean_native", s.checked_environment);
        workspace_runtime_module.addImport("fixture_lane", s.fixture_lane);
        const workspace_runtime_checks = s.b.step(
            "check-workspace-runtime",
            "Qualify runtime selection and bilateral workspace custody",
        );
        const runtime_workspace_group = s.b.option(
            enum { selection, succession },
            "runtime-workspace-group",
            "Select independent runtime workspace qualification cases (default: all)",
        );
        const workspace_runtime_tests = s.native_graph.testModuleGrouped(
            workspace_runtime_checks,
            workspace_runtime_module,
            &.{
                &.{ "runtime selection", "terminal parent cancellation", "scheduler bounds" },
                &.{
                    "delayed controls",
                    "controller succession precedes",
                    "controller succession preserves",
                    "native placement carries the current cut",
                    "frozen controller",
                },
            },
            if (runtime_workspace_group) |group| @backingInt(group) else null,
        );
        s.b.step(
            "build-workspace-runtime-check",
            "Build the retained runtime workspace test executable",
        )
            .dependOn(&s.b.addInstallArtifact(workspace_runtime_tests, .{
            .dest_dir = .{ .override = .{ .custom = "verification" } },
            .dest_sub_path = "workspace-runtime",
        }).step);
        s.workspace_checks.dependOn(s.workspace_general);
        s.native_checks.dependOn(s.workspace_checks);
    }

    fn workspacePeers(s: *BuildGraph) void {
        const workspace_semantics_module = s.native_graph.module(
            "test/protean/workspace_semantics.zig",
        );
        workspace_semantics_module.strip = s.optimize != .debug;
        workspace_semantics_module.addImport("kosmos", s.checked_kosmos);
        workspace_semantics_module.addImport("protean_native", s.checked_environment);
        workspace_semantics_module.addImport("fixture_lane", s.fixture_lane);
        s.workspace_peer = s.native_graph.emitter(
            "workspace-semantics",
            workspace_semantics_module,
        );
        s.b.step("build-workspace-peer", "Build the verification-only source and capsule byte peer")
            .dependOn(
            &s.b.addInstallArtifact(s.workspace_peer, .{ .dest_dir = .{ .override = .{
                .custom = "verification",
            } } }).step,
        );
        const mobility_peer_module = s.native_graph.module(
            "test/protean/runtime_mobility_peer.zig",
        );
        mobility_peer_module.strip = s.optimize != .debug;
        mobility_peer_module.addImport("kosmos", s.checked_kosmos);
        mobility_peer_module.addImport("protean_native", s.checked_environment);
        s.mobility_peer = s.native_graph.emitter("runtime-mobility-peer", mobility_peer_module);
        s.b.step(
            "build-runtime-mobility-peer",
            "Build the source-emission and read-only mobility fixture peer",
        )
            .dependOn(
            &s.b.addInstallArtifact(s.mobility_peer, .{ .dest_dir = .{ .override = .{
                .custom = "verification",
            } } }).step,
        );
    }

    fn workspaceSemantics(s: *BuildGraph) void {
        const workspace_semantics_run = nativeCheckCommand(s.b);
        workspace_semantics_run.addArg("node");
        workspace_semantics_run.addFileArg2(s.b.path("test/protean/workspace_semantics.mjs"), .{});
        workspace_semantics_run.addArtifactArg(s.workspace_peer);
        workspace_semantics_run.addFileArg2(s.horosRoot().path(s.b, "test/v2/source_oracle.mjs"), .{
            .make_absolute = true,
        });
        workspace_semantics_run.addFileArg2(s.host_kosmos.path("package.json"), .{
            .make_absolute = true,
        });
        if (s.b.option(
            std.Build.LazyPath,
            "workspace-wasm",
            "Kosmos kernel for generated workspace native/WASM comparison",
        )) |wasm|
            workspace_semantics_run.addFileArg2(wasm, .{ .make_absolute = true });
        const workspace_semantics = s.b.step(
            "check-workspace-semantics",
            "Compare newly generated workspace programs with the independent source oracle",
        );
        workspace_semantics.dependOn(&workspace_semantics_run.step);
        s.native_checks.dependOn(workspace_semantics);
    }

    fn publishNative(s: *BuildGraph) void {
        s.b.addNamedLazyPath("horos-license", s.horosRoot().path(s.b, "LICENSE"));
        s.b.addNamedLazyPath("kosmos-license", s.host_kosmos.path("LICENSE"));
        s.b.addNamedLazyPath("native-sqlite-source", s.sqlite_source);
        s.b.addNamedLazyPath("native-clang-inputs", s.clang_inputs);
        if (s.native_direct) s.b.addNamedLazyPath("native-direct", s.clang_inputs);
        s.b.installArtifact(s.host_tool);
        s.b.modules.put(
            s.b.allocator,
            s.b.dupe("protean_native"),
            s.public_environment,
        ) catch @panic("out of memory");
        s.b.modules.put(
            s.b.allocator,
            s.b.dupe("protean_launch"),
            s.public_launch,
        ) catch @panic("out of memory");
        s.b.modules.put(
            s.b.allocator,
            s.b.dupe("protean_native_data"),
            s.native_data,
        ) catch @panic("out of memory");
        s.b.modules.put(
            s.b.allocator,
            s.b.dupe("protean_native_contracts"),
            s.native_contracts,
        ) catch @panic("out of memory");
        s.b.modules.put(
            s.b.allocator,
            s.b.dupe("protean_native_types"),
            s.native_protean,
        ) catch @panic("out of memory");
    }

    fn productBuild(s: *BuildGraph) void {
        const native_modules: @import("build_native.zig").Modules = .{
            .root = s.b.path("."),
            .horos_license = s.horosRoot().path(s.b, "LICENSE"),
            .kosmos_license = s.host_kosmos.path("LICENSE"),
            .protean = s.protean,
            .horos = s.horos,
            .data = s.data,
            .contracts = s.contracts,
            .native = s.public_environment,
            .launch = s.public_launch,
            .native_data = s.native_data,
            .native_contracts = s.native_contracts,
            .native_protean = s.native_protean,
            .sqlite_source = s.sqlite_source,
            .host_tool = s.host_tool,
            .clang_inputs = s.clang_inputs,
            .native_direct = s.native_direct,
            .reference_product = true,
        };
        s.study_manifest = @import("build_native.zig").createManifest(
            s.b,
            native_modules,
            "protean-study",
            .{
                .image = s.study_image,
                .application = s.study_application,
                .types = s.b.path("examples/adaptive/types.zig"),
            },
            s.public_environment.resolved_target.?,
            s.public_environment.optimize.?,
        );
        s.adaptive_product = @import(
            "build_native.zig",
        ).addWithModules(s.b, native_modules, .{
            .name = "protean",
            .application = .{ .emitted = .{
                .image = s.adaptive_image,
                .application = s.adaptive_application,
                .types = s.b.path("examples/adaptive/types.zig"),
            } },
            .environment = s.b.path("examples/adaptive/environment.zig"),
        });
        const adaptive_reference = s.b.step(
            "protean",
            "Build the native Kosmos reference host for the adaptive program",
        );
        adaptive_reference.dependOn(&s.adaptive_product.install.step);
        adaptive_reference.dependOn(s.adaptive_image_step);
        s.native_executable.dependOn(adaptive_reference);
    }

    fn repairSources(
        s: *BuildGraph,
        native: *std.Build.Module,
        example: *std.Build.Module,
    ) *std.Build.Module {
        const module = s.b.createModule(.{
            .root_source_file = s.b.path("tools/evaluation/interface_repair_sources.zig"),
        });
        module.addImport("projection_example", example);
        module.addImport("protean_native", native);
        module.addImport("protean_contracts", native.import_table.get("protean_contracts").?);
        module.addImport("horos", native.import_table.get("horos").?);
        return module;
    }

    fn studyAssets(s: *BuildGraph, module: *std.Build.Module) void {
        module.addAnonymousImport("study_image", .{ .root_source_file = s.study_image });
        module.addAnonymousImport("study_application", .{
            .root_source_file = s.study_application,
        });
    }

    fn recurrenceDriver(s: *BuildGraph) void {
        const root = s.b.allocator.create(std.Build.Module) catch @panic("out of memory");
        root.init(s.b, .{ .existing = s.adaptive_product.executable.root_module });
        root.strip = s.optimize != .debug;
        root.import_table = root.import_table.clone(s.b.allocator) catch @panic("out of memory");
        s.studyAssets(root);
        root.addAnonymousImport("study_manifest", .{ .root_source_file = s.study_manifest });
        const example = s.b.createModule(.{
            .root_source_file = s.b.path("examples/adaptive/projection_example.zig"),
        });
        example.addImport("horos", s.native_horos);
        example.addImport("protean_contracts", s.native_contracts);
        example.addImport("protean_native", s.public_environment);
        root.addImport("interface_repair_sources", s.repairSources(s.public_environment, example));
        const crash_backend = s.crashBackend();
        const shared = s.checked_environment == s.public_environment and
            s.adaptive_product.executable.use_llvm == crash_backend;
        root.root_source_file = if (shared)
            s.b.path("test/protean/native_recovery_crash.zig")
        else
            s.b.path("tools/evaluation/recurrence_entry.zig");
        if (shared) {
            root.addImport("protean", s.native_protean);
            root.addImport("horos", s.native_horos);
            root.addImport("horos_data", s.native_data);
            root.addImport("kosmos", s.native_kosmos);
        }
        root.addAnonymousImport("zig_test_runner", .{
            .root_source_file = s.b.graph.path(.zig_lib, "compiler/test_runner.zig"),
        });
        const executable = s.b.addTest(.{
            .name = "protean-recurrence-driver",
            .filters = &.{"process-crash-controller-only"},
            .root_module = root,
            .test_runner = .{
                .path = s.b.path("tools/evaluation/recurrence_driver.zig"),
                .mode = .simple,
            },
            .use_llvm = s.adaptive_product.executable.use_llvm,
        });
        if (shared) s.recovery_probe = executable;
        const install = s.b.addInstallArtifact(executable, .{});
        const driver = s.b.step(
            "recurrence-driver",
            "Build the private recurrence evaluation driver",
        );
        driver.dependOn(&install.step);
        driver.dependOn(s.adaptive_image_step);
        s.recurrenceDriverChecks(executable);
    }

    fn recurrenceDriverChecks(s: *BuildGraph, executable: *std.Build.Step.Compile) void {
        const check = nativeCheckCommand(s.b);
        const product = s.adaptive_product.executable.getEmittedBin();
        check.addArgs(&.{ "node", "test/protean/recurrence_driver.mjs" });
        check.addFileArg2(executable.getEmittedBin(), .{ .make_absolute = true });
        check.addFileArg2(s.adaptive_application, .{ .make_absolute = true });
        check.addFileArg2(product, .{ .make_absolute = true });
        if (s.native_direct) s.directHashCheck(&check.step);
        s.b.step("check-recurrence-driver", "Check sealed capture and external crash recovery")
            .dependOn(&check.step);
        s.native_checks.dependOn(&check.step);
        const recurrence = nativeCheckCommand(s.b);
        recurrence.addArgs(&.{
            "node",
            "--test",
            "test/protean/recurrence.test.mjs",
            "test/protean/recurrence_delivery.test.mjs",
            "test/protean/recurrence_online.test.mjs",
            "test/protean/request_profile.test.mjs",
            "test/protean/interface_repair.test.mjs",
            "test/protean/interface_repair_campaign.test.mjs",
            "test/protean/interface_repair_task.test.mjs",
            "test/protean/interface_repair_trace.test.mjs",
        });
        s.native_owner_support.dependOn(&recurrence.step);
    }

    fn directHashCheck(s: *BuildGraph, check: *std.Build.Step) void {
        s.hashCheck(check, .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl }, false);
    }

    fn hashCheck(
        s: *BuildGraph,
        check: *std.Build.Step,
        query: std.Target.Query,
        use_llvm: ?bool,
    ) void {
        var baseline = query;
        baseline.cpu_model = .baseline;
        baseline.cpu_features_add = .empty;
        baseline.cpu_features_sub = .empty;
        const target = s.b.resolveTargetQuery(baseline);
        const hash = s.b.createModule(.{
            .root_source_file = s.b.path("runtime/native/hash.zig"),
            .target = target,
            .optimize = s.optimize,
            .strip = true,
        });
        linkAcceleratedHash(s.b, hash, target, s.optimize, use_llvm);
        const tests = s.native_graph.testModule(check, hash);
        tests.use_llvm = use_llvm;
    }

    fn nativeSmoke(s: *BuildGraph) void {
        const adaptive_peer = nativeCheckCommand(s.b);
        adaptive_peer.addArgs(&.{ "node", "test/protean/native_adaptive.mjs" });
        adaptive_peer.addFileArg2(s.adaptive_product.executable.getEmittedBin(), .{
            .make_absolute = true,
        });
        adaptive_peer.addFileArg2(s.adaptive_application, .{ .make_absolute = true });
        adaptive_peer.addFileArg2(s.adaptive_image, .{ .make_absolute = true });
        adaptive_peer.addArgs(&.{ "smoke", "", @tagName(s.realizations.product) });
        s.native_executable.dependOn(&adaptive_peer.step);
        const placement_peer = nativeCheckCommand(s.b);
        placement_peer.addArgs(&.{ "node", "test/protean/native_placement.mjs" });
        placement_peer.addFileArg2(s.adaptive_product.executable.getEmittedBin(), .{
            .make_absolute = true,
        });
        placement_peer.step.dependOn(&adaptive_peer.step);
        s.b.step(
            "check-native-placement",
            "Qualify authenticated placement between native processes",
        ).dependOn(
            &placement_peer.step,
        );
        s.native_executable.dependOn(&placement_peer.step);
    }

    fn runtimeDiagnostics(s: *BuildGraph) void {
        const runtime_peer = nativeCheckCommand(s.b);
        runtime_peer.addArgs(&.{ "node", "test/protean/native_runtime.mjs" });
        runtime_peer.addFileArg2(s.adaptive_product.executable.getEmittedBin(), .{
            .make_absolute = true,
        });
        runtime_peer.addFileArg2(s.adaptive_application, .{ .make_absolute = true });
        runtime_peer.addArg("");
        runtime_peer.addArtifactArg(s.mobility_peer);
        s.b.step(
            "check-native-runtime",
            "Qualify scripted optional runtime choices through " ++
                "native inference and workspace boundaries",
        ).dependOn(
            &runtime_peer.step,
        );
        const retention_check = s.b.step(
            "check-workspace-runtime-retention",
            "Resume an old task with its retained original executable " ++
                "after installing the new product",
        );
        if (s.b.option(
            std.Build.LazyPath,
            "previous-runtime",
            "Retained previous Protean executable for namespace compatibility qualification",
        )) |previous| {
            const retention_run = s.b.addSystemCommand(&.{
                "node",
                "test/protean/workspace_runtime_retention.mjs",
            });
            retention_run.addFileArg2(previous, .{ .make_absolute = true });
            retention_run.addArtifactArg(s.adaptive_product.executable);
            retention_check.dependOn(&retention_run.step);
        } else retention_check.dependOn(
            &s.b.addFail(
                "select -Dprevious-runtime=<retained executable> for the old-task witness",
            ).step,
        );
    }

    fn httpsConsumer(s: *BuildGraph) void {
        const consumer_module = s.b.createModule(.{
            .root_source_file = s.b.path("test/protean/https_probe.zig"),
            .target = s.native_graph.target orelse s.b.graph.host,
            .optimize = s.optimize,
            .strip = s.optimize != .debug,
            .imports = &.{
                .{ .name = "kosmos", .module = s.checked_kosmos },
                .{ .name = "horos_data", .module = s.native_graph.data },
                .{ .name = "protean_native", .module = s.checked_environment },
                .{ .name = "protean_contracts", .module = s.native_graph.contracts },
            },
        });
        const consumer = s.b.addExecutable(.{
            .name = "protean-https-probe",
            .root_module = consumer_module,
            .use_llvm = if (linuxX86(s.native_target)) false else null,
        });
        consumer.step.dependOn(&s.native_guard.step);
        const https_peer = nodeCommand(s.b);
        https_peer.addArgs(&.{ "node", "test/protean/native_https.mjs" });
        https_peer.addFileArg2(consumer.getEmittedBin(), .{ .make_absolute = true });
        s.native_consumer.dependOn(&https_peer.step);
    }

    fn unsupportedProduct(s: *BuildGraph) void {
        const unsupported = s.b.addFail(
            "native product supports aarch64-macos and x86_64-linux-musl",
        );

        s.native_consumer.dependOn(&unsupported.step);
        s.native_packaged.dependOn(&unsupported.step);
        s.native_executable.dependOn(&unsupported.step);
    }

    fn nativeSuite(s: *BuildGraph) void {
        // These roots share exact module identities; compile their retained
        // tests together instead of rebuilding the same compiler eleven times.
        s.native_suite = s.native_graph.module("test/protean/native_tests.zig");
        // Generic owner/evaluator instantiations inherit the root's mode.
        // Keep execution representative of the requested product build.
        s.native_suite.strip = s.optimize != .debug;
        s.native_suite.addImport("kosmos", s.checked_kosmos);
        s.native_suite.addImport("protean_native", s.checked_environment);
        s.native_suite.addImport("protean_launch", s.checked_launch);
        s.native_suite.addImport("fixture_lane", s.fixture_lane);
        const law_options = s.b.addOptions();
        law_options.addOption(?u32, "executor_walks", s.b.option(
            u32,
            "executor-walks",
            "Seeded executor walks the transcript law runs instead of its lane's planned count",
        ));
        s.native_suite.addOptions("law_options", law_options);
        const adaptive_test_types = s.native_graph.module("examples/adaptive/types.zig");
        const adaptive_report = s.native_graph.module("examples/adaptive/report.zig");
        adaptive_report.addImport("application_types", adaptive_test_types);
        s.native_suite.addImport("adaptive_report", adaptive_report);
        const adaptive_test_environment = s.native_graph.module(
            "examples/adaptive/environment.zig",
        );
        adaptive_test_environment.addImport("application_types", adaptive_test_types);
        adaptive_test_environment.addImport("protean_native", s.checked_environment);
        s.native_suite.addImport("adaptive_types", adaptive_test_types);
        s.native_suite.addImport("adaptive_environment", adaptive_test_environment);
        const projection_example =
            s.native_graph.module("examples/adaptive/projection_example.zig");
        projection_example.addImport("protean_native", s.checked_environment);
        s.native_suite.addImport("projection_example", projection_example);
        s.native_suite.addImport(
            "interface_repair_sources",
            s.repairSources(s.checked_environment, projection_example),
        );
        s.native_suite.addAnonymousImport(
            "adaptive_image",
            .{ .root_source_file = s.adaptive_image },
        );
        s.native_suite.addAnonymousImport("adaptive_application", .{
            .root_source_file = s.adaptive_application,
        });
        s.studyAssets(s.native_suite);
        const native_asset_writer = s.native_graph.module("tools/native/emit.zig");
        s.native_suite.addImport("native_asset_writer", native_asset_writer);
    }

    fn nativeOwner(s: *BuildGraph) void {
        inline for (.{
            .{ "adaptive", "test/protean/native_adaptive_tests.zig" },
            .{ "tasks", "test/protean/native_owner_tests.zig" },
        }) |group| {
            const suite = s.b.allocator.create(std.Build.Module) catch @panic("out of memory");
            suite.init(s.b, .{ .existing = s.native_suite });
            suite.root_source_file = s.b.path(group[1]);
            if (comptime std.mem.eql(u8, group[0], "tasks")) {
                suite.import_table = suite.import_table.clone(
                    s.b.allocator,
                ) catch @panic(
                    "out of memory",
                );
                _ = suite.import_table.swapRemove("adaptive_image");
                _ = suite.import_table.swapRemove("adaptive_application");
                _ = suite.import_table.swapRemove("study_image");
                _ = suite.import_table.swapRemove("study_application");
            }
            const checks = s.b.step(
                "check-native-owner-" ++ group[0],
                "Qualify native " ++ group[0] ++ " contracts",
            );
            const tests = if (comptime std.mem.eql(u8, group[0], "adaptive"))
                s.native_graph.testModuleGrouped(checks, suite, s.groups.adaptive, null)
            else
                s.native_graph.testModuleGrouped(checks, suite, s.groups.owner, null);
            if (linuxX86(s.b.graph.host)) tests.use_llvm = false;
            if (comptime std.mem.eql(u8, group[0], "tasks")) {
                s.nativeEmbeddingDiagnostic(suite);
                s.nativeLaws(suite);
                s.nativeOwnerRealization(suite);
                s.nativeOwnerConcurrency(suite);
                s.nativeAhead(suite);
                s.nativePromotion(suite);
            }
            s.retainedCheck("native-owner-" ++ group[0], tests);
            s.native_owner_integration.dependOn(checks);
        }
    }

    fn nativeAhead(s: *BuildGraph, owner: *std.Build.Module) void {
        const checks = s.b.step(
            "check-native-ahead",
            "Qualify certification of roots Kosmos compiled ahead of time (needs -Dahead)",
        );
        if (s.ahead == null) {
            const missing = s.b.addFail("the ahead-of-time certification checks need -Dahead");
            checks.dependOn(&missing.step);
            s.b.step(
                "build-native-ahead-check",
                "Build the retained native-ahead test executable (needs -Dahead)",
            ).dependOn(&missing.step);
            return;
        }
        const suite = s.b.allocator.create(std.Build.Module) catch @panic("out of memory");
        suite.init(s.b, .{ .existing = owner });
        suite.root_source_file = s.b.path("test/protean/native_ahead_tests.zig");
        const tests = s.native_graph.testModuleFiltered(checks, suite, &.{"ahead_certification."});
        tests.use_llvm = true;
        s.retainedCheck("native-ahead", tests);
    }

    fn nativePromotion(s: *BuildGraph, owner: *std.Build.Module) void {
        inline for (.{
            .{ "fixture", "native_promotion. export one workspace child" },
            .{ "proof", "native_promotion. execute one exported entry" },
        }) |part| {
            const name = "native-promotion-" ++ part[0];
            const proof = comptime std.mem.eql(u8, part[0], "proof");
            const suite = if (proof) s.b.createModule(.{
                .root_source_file = s.b.path("test/protean/promotion_proof.zig"),
                .target = s.native_graph.target orelse s.b.graph.host,
                .optimize = s.optimize,
                .strip = false,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "kosmos", .module = s.checked_kosmos },
                    .{ .name = "horos_data", .module = s.native_graph.data },
                    .{ .name = "protean_contracts", .module = s.native_graph.contracts },
                },
            }) else blk: {
                const root = s.b.allocator.create(std.Build.Module) catch @panic("out of memory");
                root.init(s.b, .{ .existing = owner });
                root.root_source_file = s.b.path("test/protean/promotion_build.zig");
                break :blk root;
            };
            const tests = s.native_graph.compileTests(suite, &.{part[1]});
            if (linuxX86(s.b.graph.host)) tests.use_llvm = proof;
            if (proof and s.ahead == null) {
                const missing = s.b.addFail("promotion proof needs one exported -Dahead entry");
                tests.step.dependOn(&missing.step);
            }
            s.retainedCheck(name, tests);
        }
    }

    fn retainedCheck(s: *BuildGraph, name: []const u8, tests: *std.Build.Step.Compile) void {
        s.b.step(
            s.b.fmt("build-{s}-check", .{name}),
            s.b.fmt("Build the retained {s} test executable", .{name}),
        ).dependOn(&s.b.addInstallArtifact(tests, .{
            .dest_dir = .{ .override = .{ .custom = "verification" } },
            .dest_sub_path = name,
        }).step);
    }

    fn nativeLaws(s: *BuildGraph, suite: *std.Build.Module) void {
        const laws = s.b.step(
            "check-native-laws",
            "Qualify the realization laws of native root execution",
        );
        var filters: std.ArrayList([]const u8) = .empty;
        for (s.groups.laws) |group| filters.appendSlice(
            s.b.allocator,
            group,
        ) catch @panic("out of memory");
        const tests = s.native_graph.compileTests(suite, filters.items);
        if (linuxX86(s.b.graph.host)) tests.use_llvm = false;
        s.native_graph.runGrouped(laws, tests, s.groups.laws);
        s.realizationControls(laws);
        s.retainedCheck("native-laws", tests);
    }

    fn nativeOwnerRealization(s: *BuildGraph, suite: *std.Build.Module) void {
        const realized = s.b.step(
            "check-native-owner-realization",
            "Qualify the owner laws and certification that run on the test realization",
        );
        var filters: std.ArrayList([]const u8) = .empty;
        var groups: std.ArrayList([]const []const u8) = .empty;
        for (s.groups.realization_owner) |index| {
            const group = s.groups.owner[index];
            filters.appendSlice(s.b.allocator, group) catch @panic("out of memory");
            groups.append(s.b.allocator, group) catch @panic("out of memory");
        }
        const tests = s.native_graph.compileTests(suite, filters.items);
        if (linuxX86(s.b.graph.host)) tests.use_llvm = false;
        s.native_graph.runGrouped(realized, tests, groups.items);
        s.retainedCheck("native-owner-realization", tests);
    }

    fn nativeOwnerConcurrency(s: *BuildGraph, suite: *std.Build.Module) void {
        const concurrent = s.b.step(
            "check-native-owner-concurrency",
            "Qualify the plan and runtime-switch jobs on an LLVM build",
        );
        var filters: std.ArrayList([]const u8) = .empty;
        var groups: std.ArrayList([]const []const u8) = .empty;
        for (s.groups.concurrency) |index| {
            const group = s.groups.owner[index];
            filters.appendSlice(s.b.allocator, group) catch @panic("out of memory");
            groups.append(s.b.allocator, group) catch @panic("out of memory");
        }
        const root: []const []const u8 = &.{"native_owner_tests.test_"};
        groups.append(s.b.allocator, root) catch @panic("out of memory");
        const tests = s.native_graph.compileTests(suite, filters.items);
        tests.use_llvm = true;
        s.native_graph.runGrouped(concurrent, tests, groups.items);
        s.retainedCheck("native-owner-concurrency", tests);
        const host = s.b.graph.host.result;
        if (host.os.tag == .macos and host.cpu.arch == .aarch64 and s.optimize == .safe and
            s.ahead == null and s.realizations.tests == .core)
        {
            var combined_filters = filters.clone(s.b.allocator) catch @panic("out of memory");
            for (s.groups.laws) |group| {
                combined_filters.appendSlice(s.b.allocator, group) catch @panic("out of memory");
            }
            const combined = s.native_graph.compileTests(suite, combined_filters.items);
            combined.use_llvm = true;
            s.retainedCheck("native-owner-laws-concurrency", combined);
        }
    }

    fn realizationControls(s: *BuildGraph, laws: *std.Build.Step) void {
        const blind = s.b.step(
            "check-realization-blind",
            "Reject realization reads from code outside the root turn executor",
        );
        laws.dependOn(blind);
        const member = "no field or member function named 'realization' in ";
        const service = "in struct 'tasks.Service(realization_types.Types)'";
        const executor = "root source file struct 'executor' has no member named ";
        const Control = struct { []const u8, []const u8, bool };
        for ([_]Control{
            .{ "realization_service_roots", member ++ "'driver.Roots'", true },
            .{ "realization_active_root", member ++ "'driver.Root'", true },
            .{ "realization_service_program", "no field named 'program' " ++ service, true },
            .{
                "realization_profile",
                "no field named 'realization' in struct 'tasks.types.Profile'",
                true,
            },
            .{ "realization_service_witness", "no field named 'witness' " ++ service, true },
            .{ "realization_task_default", "has no member named 'test_realization'", true },
            .{ "realization_native_options", "has no member named 'test_realization'", true },
            .{ "realization_driver", "'realization' is not marked 'pub'", true },
            .{ "realization_test_default", executor ++ "'product_realization'", true },
            .{ "realization_selection", executor ++ "'test_selection'", true },
            .{ "realization_product_default", executor ++ "'product_realization'", false },
            .{ "realization_witness_cast", executor ++ "'Witness'", true },
            .{ "realization_retained_turn", "comparison of 'driver.Suspension' with null", true },
            .{
                "realization_turn_segment",
                "no field named 'segment' in struct 'driver.Turned'",
                true,
            },
            .{
                "realization_reuse",
                "no field or member function named 'reusable' in 'driver.Root'",
                true,
            },
        }) |control| {
            const root = s.b.createModule(.{
                .root_source_file = s.b.path(
                    s.b.fmt("test/compile_fail/{s}.zig", .{control[0]}),
                ),
                .target = s.native_graph.target orelse s.b.graph.host,
                .optimize = s.optimize,
                .imports = &.{
                    .{ .name = "protean_native", .module = s.checked_environment },
                    .{ .name = "protean_evaluator", .module = s.checked_evaluator },
                },
            });
            root.addOptions("native_options", s.checked_options);
            const rejected = if (control[2])
                s.b.addTest(.{ .name = control[0], .root_module = root })
            else
                s.b.addObject(.{ .name = control[0], .root_module = root });
            rejected.expect_errors = .{ .contains = control[1] };
            rejected.step.dependOn(s.native_graph.gate);
            blind.dependOn(&rejected.step);
        }
        s.launchModuleControl(blind);
    }

    fn launchModuleControl(s: *BuildGraph, blind: *std.Build.Step) void {
        const native_scope = s.nativeTestRoot(s.checked_environment);
        native_scope.root_source_file = s.b.path("test/compile_fail/realization_launch_module.zig");
        const launch_import = s.b.addObject(.{
            .name = "realization_launch_module",
            .root_module = native_scope,
        });
        launch_import.expect_errors = .{
            .contains = "no module named 'protean_launch' available within module 'root'",
        };
        launch_import.step.dependOn(s.native_graph.gate);
        blind.dependOn(&launch_import.step);
    }

    fn nativeEmbeddingDiagnostic(s: *BuildGraph, suite: *std.Build.Module) void {
        const check = s.b.step(
            "check-native-embedding",
            "Diagnose session and notification owners",
        );
        const tests = s.native_graph.testModuleFiltered(check, suite, &.{
            "public session owns worker lifetime",
            "public session task pages",
            "public session gates computed effects",
            "durable owner replays work",
            "native_notification.test",
            "retained attempt views",
            "read-only namespace task audit",
        });
        if (linuxX86(s.b.graph.host)) tests.use_llvm = false;
        const root = s.nativeTestRoot(s.checked_environment);
        const audit = s.native_graph.testModuleFiltered(check, root, &.{
            "namespace read-only audit",
            "non-transmission evidence",
        });
        if (linuxX86(s.b.graph.host)) audit.use_llvm = false;
    }

    fn workspaceRecovery(s: *BuildGraph) void {
        const workspace_recovery_tests = s.b.addTest(.{
            .root_module = s.native_suite,
            .filters = &.{"adaptive workspace"},
            .use_llvm = if (linuxX86(s.b.graph.host)) s.optimize != .debug else null,
        });
        workspace_recovery_tests.step.dependOn(s.native_graph.gate);
        const workspace_recovery_run = s.b.addRunArtifact(workspace_recovery_tests);
        workspace_recovery_run.has_side_effects = true;
        s.b.step(
            "check-workspace-recovery",
            "Qualify workspace construction recovery through the adaptive controller",
        ).dependOn(
            &workspace_recovery_run.step,
        );
    }

    fn scheduler(s: *BuildGraph) void {
        // Reuse the fixture's complete import graph; keep the measured root in
        // the requested optimization mode.
        const scheduler_module = s.b.allocator.create(
            std.Build.Module,
        ) catch @panic(
            "out of memory",
        );
        scheduler_module.init(s.b, .{ .existing = s.native_suite });
        scheduler_module.root_source_file = s.b.path("test/protean/native_scheduler_benchmark.zig");
        scheduler_module.optimize = s.optimize;
        const scheduler_tests = s.b.addTest(.{
            .root_module = scheduler_module,
            .filters = &.{"native scheduler backlog benchmark"},
        });
        scheduler_tests.step.dependOn(&s.native_guard.step);
        const scheduler_run = s.b.addRunArtifact(scheduler_tests);
        scheduler_run.has_side_effects = true;
        s.scheduler_benchmark.dependOn(&scheduler_run.step);
    }

    fn startupBenchmark(s: *BuildGraph) void {
        const suite = s.b.allocator.create(std.Build.Module) catch @panic("out of memory");
        suite.init(s.b, .{ .existing = s.native_suite });
        suite.root_source_file = s.b.path("test/protean/native_startup_benchmark.zig");
        suite.optimize = s.optimize;
        const tests = s.b.addTest(.{
            .root_module = suite,
            .filters = &.{"native startup admission benchmark"},
        });
        tests.step.dependOn(&s.native_guard.step);
        const run = s.b.addRunArtifact(tests);
        run.has_side_effects = true;
        s.b.step("bench-native-startup", "Measure application and service preparation")
            .dependOn(&run.step);
    }

    fn adaptiveResponse(s: *BuildGraph) void {
        // History validation dominates test execution. Optimize its existing
        // cases with LLVM while preserving the requested mode, including Debug.
        const adaptive_response_suite = s.native_graph.module(
            "test/protean/adaptive_responses.zig",
        );
        adaptive_response_suite.strip = s.optimize != .debug;
        adaptive_response_suite.addImport("protean_native", s.checked_environment);
        const adaptive_response_tests = s.b.addTest(.{
            .root_module = adaptive_response_suite,
            .use_llvm = if (linuxX86(s.b.graph.host)) s.optimize != .debug else null,
        });
        adaptive_response_tests.step.dependOn(s.native_graph.gate);
        const adaptive_response_run = s.b.addRunArtifact(adaptive_response_tests);
        adaptive_response_run.has_side_effects = true;
        s.native_owner_support.dependOn(&adaptive_response_run.step);
        s.b.step(
            "check-adaptive-context",
            "Qualify retained adaptive context projection and explicit view selection",
        ).dependOn(
            &adaptive_response_run.step,
        );
    }

    fn crashBackend(s: *const BuildGraph) ?bool {
        return if (linuxX86(s.b.graph.host)) false else null;
    }

    fn nativeTestRoot(s: *BuildGraph, source: *std.Build.Module) *std.Build.Module {
        const root = s.b.allocator.create(std.Build.Module) catch @panic("out of memory");
        root.init(s.b, .{ .existing = source });
        root.strip = s.optimize != .debug;
        return root;
    }

    fn nativeCrash(s: *BuildGraph) void {
        // Zig does not collect test declarations from named dependency modules.
        // Run the runtime's own root explicitly; the integration root above
        // independently exercises its public task owner with authored programs.
        const units = s.b.step(
            "check-native-units",
            "Run the native runtime unit tests, including storage and recovery",
        );
        const qualifying = s.b.option(
            bool,
            "qualify-storage",
            "Report native units and build the standalone storage probe",
        ) orelse false;
        for ([_]*std.Build.Module{ s.checked_environment, s.checked_launch }) |source| {
            const native_unit_tests = s.nativeTestRoot(source);
            if (qualifying) {
                const tests = s.native_graph.compileTests(native_unit_tests, &.{});
                const run = nativeCheckCommand(s.b);
                run.addArgs(&.{ "node", "tools/native/qualification_tests.mjs" });
                run.addFileArg2(tests.getEmittedBin(), .{ .make_absolute = true });
                run.addArg("--native-units");
                units.dependOn(&run.step);
            } else {
                _ = s.native_graph.testModule(units, native_unit_tests);
            }
        }
        s.native_owner_support.dependOn(units);
        const crash_module = s.native_graph.module("test/protean/native_recovery_crash.zig");
        crash_module.strip = s.optimize != .debug;
        crash_module.addImport("kosmos", s.checked_kosmos);
        crash_module.addImport("protean_native", s.checked_environment);
        crash_module.addImport("protean_launch", s.checked_launch);
        // Private history/Worker access stays in the test graph. The Node
        // controller owns process death and independent reopen.
        const shared = if (qualifying) null else s.recovery_probe;
        const crash_probe = shared orelse s.b.addTest(.{
            .name = "protean-recovery-crash",
            .root_module = crash_module,
            .filters = &.{"process-crash-controller-only"},
            .use_llvm = s.crashBackend(),
        });
        crash_probe.step.dependOn(&s.native_guard.step);
        s.retainedCheck("native-recovery-crash", crash_probe);
        const crash_check = nativeCheckCommand(s.b);
        crash_check.addArgs(&.{ "node", "test/protean/native_recovery_crash.mjs" });
        crash_check.addFileArg2(crash_probe.getEmittedBin(), .{ .make_absolute = true });
        if (s.b.graph.host.result.os.tag == .macos and
            s.b.graph.host.result.cpu.arch == .aarch64)
        {
            const power = nativeCheckCommand(s.b);
            power.addArgs(&.{ "uv", "run", "--no-project", "python" });
            power.addFileArg2(s.b.path("test/protean/storage/power_loss.py"), .{});
            power.addFileArg2(crash_probe.getEmittedBin(), .{ .make_absolute = true });
            power.addPassthruArgs();
            power.step.dependOn(s.python_types);
            s.b.step("check-storage-power", "Reopen native storage at simulated power cuts")
                .dependOn(&power.step);
        }
        s.b.step(
            "check-native-recovery-crash",
            "Kill and reopen native occurrence/recovery owners at durable boundaries",
        ).dependOn(
            &crash_check.step,
        );
        s.native_owner_support.dependOn(&crash_check.step);
    }

    fn missingNative(s: *BuildGraph) void {
        const missing = s.b.addFail(
            "enable -Dnative=true with authenticated Kosmos and SQLite sources",
        );
        s.native_checks.dependOn(&missing.step);
        s.native_owner_integration.dependOn(&missing.step);
        s.native_owner_support.dependOn(&missing.step);
        s.native_packaged.dependOn(&missing.step);
        s.native_executable.dependOn(&missing.step);
        s.native_consumer.dependOn(&missing.step);
        s.scheduler_benchmark.dependOn(&missing.step);
    }

    fn localQualification(s: *BuildGraph) void {
        if (s.b.option(std.Build.LazyPath, "clang-probe-source", "Header mutation fixture")) |src| {
            @import("tools/native/clang.zig").probeStep(s.host_tool, src);
        }
        const clang = nativeCheckCommand(s.b);
        clang.addArg("node");
        clang.addFileArg2(s.b.path("test/protean/clang_inputs.mjs"), .{});
        clang.addDirectoryArg2(s.b.graph.path(.local_cache, "clang-probe"), .{
            .make_absolute = true,
        });
        clang.setCwd(s.b.path("."));
        const clang_checks = s.b.step("check-clang-inputs", "Check bundled Clang header changes");
        clang_checks.dependOn(&clang.step);
        if (s.native_enabled) s.fast.dependOn(clang_checks);

        const qualify = nodeCommand(s.b);
        qualify.addArgs(&.{ "node", "tools/native/qualify.mjs" });
        qualify.setCwd(s.b.path("."));
        qualify.addDirectoryArg2(s.b.graph.path(.local_cache, ""), .{ .make_absolute = true });
        qualify.addDirectoryArg2(s.b.graph.path(.global_cache, ""), .{ .make_absolute = true });
        if (s.b.graph.system_package_mode) {
            const package = std.Build.package_map.get(s.horosPackage());
            const store: std.Build.LazyPath = if (package != null and package.?.available)
                .{ .cwd_relative = std.fs.path.dirname(package.?.build_root) orelse "." }
            else
                s.b.path("zig-pkg");
            qualify.addDirectoryArg2(store, .{ .make_absolute = true });
        } else qualify.addArg("");
        qualify.addPassthruArgs();
        qualify.has_side_effects = true;
        s.b.step("qualify", "Run the complete local host qualification").dependOn(&qualify.step);
    }

    fn pureChecks(s: *BuildGraph) void {
        const pure = nativeCheckCommand(s.b);
        pure.addArgs(&.{
            "node",
            "--test",
            "test/protean/values.test.mjs",
            "test/protean/qualification_tests.test.mjs",
            "test/protean/qualification_process.test.mjs",
            "test/protean/qualification_plan.test.mjs",
            "test/protean/verify_product.test.mjs",
        });
        s.check.dependOn(&pure.step);
        const inventory = nativeCheckCommand(s.b);
        inventory.addArgs(&.{ "node", "--test", "test/protean/qualification_inventory.test.mjs" });
        s.fast.dependOn(&inventory.step);
        s.aggregate.dependOn(s.check);
        s.b.step("check-authoring-core", "Check retained authoring contracts").dependOn(s.check);
        s.b.default_step = s.aggregate;
    }
};

const NativeEnvironment = struct {
    module: *std.Build.Module,
    evaluator: *std.Build.Module,
    launch: *std.Build.Module,
    options: *std.Build.Step.Options,
    clang_inputs: std.Build.LazyPath,
};

const ProductRealization = enum { core, direct };
const TestRealization = enum { core, direct, lockstep };
const Realizations = struct { product: ProductRealization, tests: TestRealization };

fn realizationOptions(b: *std.Build) Realizations {
    const product = b.option(
        ProductRealization,
        "kosmos-realization",
        "Default Kosmos realization of product services",
    ) orelse .core;
    const inherited: TestRealization = switch (product) {
        .core => .core,
        .direct => .direct,
    };
    const tests = b.option(
        TestRealization,
        "test-realization",
        "Kosmos realization of test services that do not pin one",
    ) orelse inherited;
    return .{ .product = product, .tests = tests };
}

fn jobsModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("runtime/native/jobs.zig"),
        .target = target,
        .optimize = optimize,
    });
}

fn nativeKosmos(b: *std.Build, package: *std.Build.Module) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("runtime/native/kosmos_refusal.zig"),
        .target = package.resolved_target,
        .optimize = package.optimize,
        .imports = &.{.{ .name = "raw_kosmos", .module = package }},
    });
}

fn nativeEnvironment(
    host_tool: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    package: *std.Build.Module,
    data: *std.Build.Module,
    contracts: *std.Build.Module,
    horos: *std.Build.Module,
    protean: *std.Build.Module,
    admission: *std.Build.Module,
    direct: bool,
    sqlite_source: std.Build.LazyPath,
    gate: *std.Build.Step,
    realizations: Realizations,
) NativeEnvironment {
    const b = host_tool.step.owner;
    const options = nativeOptions(b);
    const kosmos = nativeKosmos(b, package);
    const content = b.createModule(.{
        .root_source_file = b.path("runtime/native/content.zig"),
        .target = target,
        .optimize = optimize,
    });
    const launch = launchModule(b, target, optimize, kosmos, data, contracts, realizations);
    launch.addImport("protean_content", content);
    const evaluator = b.createModule(.{
        .root_source_file = b.path("runtime/native/executor.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "kosmos", .module = kosmos },
            .{ .name = "protean_launch", .module = launch },
        },
    });
    const translated_module = nativeCModule(b, target, optimize, sqlite_source, gate);
    const module = b.createModule(.{
        .root_source_file = b.path("runtime/native/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "kosmos", .module = kosmos },
            .{ .name = "horos_data", .module = data },
            .{ .name = "protean_contracts", .module = contracts },
            .{ .name = "horos", .module = horos },
            .{ .name = "protean", .module = protean },
            .{ .name = "protean_jobs", .module = jobsModule(b, target, optimize) },
            .{ .name = "_native_dependency_admission", .module = admission },
            .{ .name = "native_c", .module = translated_module },
            .{ .name = "protean_evaluator", .module = evaluator },
            .{ .name = "protean_content", .module = content },
        },
    });
    module.addOptions("native_options", options);
    const library = nativeLibrary(host_tool, target, optimize, sqlite_source, gate, direct);
    content.linkLibrary(library.library);
    return .{
        .module = module,
        .evaluator = evaluator,
        .launch = launch,
        .options = options,
        .clang_inputs = library.clang_inputs,
    };
}

fn nativeCModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    sqlite_source: std.Build.LazyPath,
    gate: *std.Build.Step,
) *std.Build.Module {
    // The exact admitted 0.17 compiler still supplies build-time translate-c.
    // Keep translation bound to that target/compiler tuple; @cImport is gone.
    const translated = b.addTranslateC(.{
        .root_source_file = b.path("runtime/native/native_c.h"),
        .target = target,
        .optimize = optimize,
    });
    translated.addIncludePath(sqlite_source);
    translated.step.dependOn(gate);
    // C has a stable ABI here. Compile the large SQLite translation unit once
    // for this target, rather than again inside every executable and test root.
    return translated.createModule();
}

fn nativeOptions(b: *std.Build) *std.Build.Step.Options {
    const options = b.addOptions();
    options.addOption(u32, "state_format", @import("build_native.zig").state_format);
    options.addOption([]const u8, "host_version", @import("build.zig.zon").version);
    return options;
}

fn launchModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    kosmos: *std.Build.Module,
    data: *std.Build.Module,
    contracts: *std.Build.Module,
    realizations: Realizations,
) *std.Build.Module {
    const selections = b.addOptions();
    selections.addOption([]const u8, "product_realization", @tagName(realizations.product));
    selections.addOption([]const u8, "test_realization", @tagName(realizations.tests));
    const launch = b.createModule(.{
        .root_source_file = b.path("runtime/native/driver.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "kosmos", .module = kosmos },
            .{ .name = "horos_data", .module = data },
            .{ .name = "protean_contracts", .module = contracts },
        },
    });
    launch.addOptions("evaluator_options", selections);
    return launch;
}

// Keep nested Node qualifiers on the build's selected toolchain and prefix.
fn pythonTypes(b: *std.Build) *std.Build.Step {
    const step = b.step(
        "check-python-types",
        "Type-check every Protean Python file with ty, every rule an error",
    );
    const ty = b.addSystemCommand(&.{"bash"});
    ty.addFileArg(b.path("tools/check-python-types.sh"));
    ty.has_side_effects = true;
    ty.expectExitCode(0);
    step.dependOn(&ty.step);
    return step;
}

fn nativeCheckCommand(b: *std.Build) *std.Build.Step.Run {
    const run = nodeCommand(b);
    // Inherited stdio holds Zig's global diagnostic lock for the whole check.
    // Capture both streams through stderr, preserving logs on success/failure
    // while independent compilers and peers continue. Positional argv remains
    // quoted, and exec preserves the checked process's exit/signal disposition.
    const prefix = [_]std.Build.Step.Run.Arg{
        .{ .bytes = "sh" },
        .{ .bytes = "-c" },
        .{ .bytes = "exec \"$@\" >&2" },
        .{ .bytes = "native-check" },
    };
    run.argv.insertSlice(b.allocator, 0, &prefix) catch @panic("out of memory");
    run.has_side_effects = true; // Checked stdio must never cache qualification.
    run.expectExitCode(0);
    return run;
}

fn nodeCommand(b: *std.Build) *std.Build.Step.Run {
    // Remove the runner context at launch, without caching the caller's PATH
    // or package/cache environment in the configured graph.
    const run = b.addSystemCommand(&.{ "env", "-u", "NODE_TEST_CONTEXT" });
    run.addFileArg2(.zig_exe, .{ .prefix = "PROTEAN_ZIG_EXE=", .make_absolute = true });
    run.addDirectoryArg2(.zig_lib, .{ .prefix = "ZIG_LIB_DIR=", .make_absolute = true });
    run.addDirectoryArg2(
        b.graph.path(.install_prefix, ""),
        .{ .prefix = "PROTEAN_BUILD_PREFIX=", .make_absolute = true },
    );
    return run;
}

fn linuxX86(target: std.Build.ResolvedTarget) bool {
    return target.result.os.tag == .linux and target.result.cpu.arch == .x86_64;
}

fn nativeLibrary(
    host_tool: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    sqlite_source: std.Build.LazyPath,
    gate: *std.Build.Step,
    direct: bool,
) struct { library: *std.Build.Step.Compile, clang_inputs: std.Build.LazyPath } {
    const b = host_tool.step.owner;
    const native = @import("build_native.zig");
    const clang = @import("tools/native/clang.zig");
    const sql_sources = b.addWriteFiles();
    _ = sql_sources.addCopyFile(sqlite_source.path(b, "sqlite3.c"), "sqlite3.c");
    _ = sql_sources.addCopyFile(sqlite_source.path(b, "sqlite3.h"), "sqlite3.h");
    sql_sources.step.dependOn(gate);
    const sqlite = clang.stageSources(host_tool, sql_sources, optimize, "sqlite3");
    const shim_sources = b.addWriteFiles();
    const shim = shim_sources.addCopyFile(b.path("runtime/native/native_c.c"), "native_c.c");
    const header = shim_sources.addCopyFile(b.path("runtime/native/native_c.h"), "native_c.h");
    const shim_stage = if (optimize == .debug)
        clang.stageSources(host_tool, shim_sources, optimize, "native_c")
    else
        null;
    const shim_source = if (shim_stage) |stage| stage.path(b, "native_c.c") else shim;
    const shim_header = if (shim_stage) |stage| stage.path(b, "native_c.h") else header;
    const config = clang.configuration(host_tool, target);
    const sql_obj = clang.object(
        config,
        target,
        optimize,
        sqlite.path(b, "sqlite3.c"),
        null,
        native.sqliteFlags(optimize),
        "sqlite3",
    );
    const shim_obj = clang.object(
        config,
        target,
        optimize,
        shim_source,
        sqlite,
        native.shimFlags(optimize),
        "native_c",
    );
    const inputs = b.addWriteFiles();
    _ = inputs.addCopyFile(shim_source, "native_c.c");
    _ = inputs.addCopyFile(shim_header, "native_c.h");
    const module = b.createModule(.{
        .root_source_file = b.path("runtime/native/hash.zig"),
        .target = target,
        .optimize = optimize,
        .strip = optimize != .debug,
        .link_libc = true,
    });
    _ = inputs.addCopyFile(sql_obj, "sqlite3.o");
    _ = inputs.addCopyFile(shim_obj, "native_c.o");
    module.addObjectFile(sql_obj);
    module.addObjectFile(shim_obj);
    linkAcceleratedHash(b, module, target, optimize, !direct);
    const library = b.addLibrary(.{
        .name = "protean-native-c",
        .linkage = .static,
        .root_module = module,
        .use_llvm = !direct,
    });
    return .{ .library = library, .clang_inputs = inputs.getDirectory() };
}

fn linkAcceleratedHash(
    b: *std.Build,
    module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    use_llvm: ?bool,
) void {
    var query = target.query;
    query.cpu_model = .baseline;
    query.cpu_features_sub = .empty;
    query.cpu_features_add = switch (target.result.cpu.arch) {
        .x86_64 => std.Target.x86.featureSet(&.{ .sha, .avx2 }),
        .aarch64 => if (target.result.os.tag == .linux)
            std.Target.aarch64.featureSet(&.{.sha2})
        else
            return,
        else => return,
    };
    module.addObject(b.addObject(.{
        .name = "protean-accelerated-sha256",
        .root_module = b.createModule(.{
            .root_source_file = b.path("runtime/native/hash_accelerated.zig"),
            .target = b.resolveTargetQuery(query),
            .optimize = optimize,
            .strip = optimize != .debug,
        }),
        .use_llvm = use_llvm,
    }));
}
