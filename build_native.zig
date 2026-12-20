//! Build/environmental API. No target program executes while generating assets.
const std = @import("std");
/// One packaging constant supplies both the namespace reader and manifest.
pub const state_format: u32 = 36;
pub const sqlite_flags: []const []const u8 = &.{
    "-std=c99",
    "-ffile-compilation-dir=.",
    "-DSQLITE_THREADSAFE=1",
    "-DSQLITE_OMIT_LOAD_EXTENSION=1",
    "-DSQLITE_DQS=0",
    "-DSQLITE_DEFAULT_MEMSTATUS=1",
    "-DSQLITE_DEFAULT_FOREIGN_KEYS=1",
};

pub fn sqliteFlags(optimize: std.lang.Optimize) []const []const u8 {
    // Reduce optimization work on the amalgamation while retaining safe mode's
    // hardening and undefined-behavior traps. Other build modes keep their defaults.
    return switch (optimize) {
        .safe => sqlite_flags ++ &[_][]const u8{"-O1"},
        .debug => sqlite_debug_flags,
        else => sqlite_flags,
    };
}

pub const shim_flags: []const []const u8 = &.{
    "-std=c99", "-ffile-compilation-dir=.", "-D_POSIX_C_SOURCE=200809L",
};

fn debugSourceFlags(comptime name: []const u8) [5][]const u8 {
    return .{
        "-Xclang",                       "-main-file-name", "-Xclang", "/protean/" ++ name,
        "-fdebug-prefix-map=/protean/=",
    };
}

const sqlite_debug_flags: []const []const u8 = sqlite_flags ++ debugSourceFlags("sqlite3.c");
const shim_debug_flags: []const []const u8 = shim_flags ++ debugSourceFlags("native_c.c");

pub fn shimFlags(optimize: std.lang.Optimize) []const []const u8 {
    return if (optimize == .debug) shim_debug_flags else shim_flags;
}

pub const Assets = struct {
    image: std.Build.LazyPath,
    application: std.Build.LazyPath,
    types: std.Build.LazyPath,
};
pub const Source = struct {
    definition: std.Build.LazyPath,
    types: std.Build.LazyPath,
    contract: enum { structural, semantic } = .structural,
    objective: enum { size, balanced, speed } = .balanced,
};
pub const Options = struct {
    name: []const u8,
    environment: std.Build.LazyPath,
    entry: ?std.Build.LazyPath = null,
    /// Reuse the complete emitted application for another target. Its type
    /// mapping travels with its image, so a second source cannot be ignored.
    application: union(enum) { source: Source, emitted: Assets },
};
pub const Product = struct {
    executable: *std.Build.Step.Compile,
    install: *std.Build.Step.InstallArtifact,
    assets: Assets,
    manifest: std.Build.LazyPath,
};

/// The dependency must select its admitted Kosmos source and SQLite with the normal
/// Protean build options. Pure authoring consumers never need those options.
pub fn addNativeSystem(b: *std.Build, dependency: *std.Build.Dependency, options: Options) Product {
    const product = addWithModules(b, .{
        .root = dependency.path("."),
        .horos_license = dependency.namedLazyPath("horos-license"),
        .kosmos_license = dependency.namedLazyPath("kosmos-license"),
        .protean = dependency.module("protean_host_authoring"),
        .horos = dependency.module("horos_host_authoring"),
        .data = dependency.module("horos_data_host"),
        .contracts = dependency.module("protean_contracts_host"),
        .native = dependency.module("protean_native"),
        .launch = dependency.module("protean_launch"),
        .native_contracts = dependency.module("protean_native_contracts"),
        .native_protean = dependency.module("protean_native_types"),
        .native_data = dependency.module("protean_native_data"),
        .sqlite_source = dependency.namedLazyPath("native-sqlite-source"),
        .host_tool = dependency.artifact("protean-native-build"),
        .clang_inputs = dependency.namedLazyPath("native-clang-inputs"),
        .native_direct = dependency.builder.named_lazy_paths.contains("native-direct"),
    }, options);
    b.getInstallStep().dependOn(&product.install.step);
    return product;
}

// Also used by Protean's own examples so the downstream and repository recipes
// select the identical builder. Module identities come from one admitted graph.
pub const Modules = struct {
    root: std.Build.LazyPath,
    horos_license: std.Build.LazyPath,
    kosmos_license: std.Build.LazyPath,
    protean: *std.Build.Module,
    horos: *std.Build.Module,
    data: *std.Build.Module,
    contracts: *std.Build.Module,
    native: *std.Build.Module,
    launch: *std.Build.Module,
    native_contracts: *std.Build.Module,
    native_protean: *std.Build.Module,
    native_data: *std.Build.Module,
    sqlite_source: std.Build.LazyPath,
    host_tool: *std.Build.Step.Compile,
    clang_inputs: std.Build.LazyPath,
    native_direct: bool = false,
    reference_product: bool = false,
};

pub fn addWithModules(b: *std.Build, modules: Modules, options: Options) Product {
    const target = modules.native.resolved_target orelse @panic("native target is required");
    const supported = (target.result.os.tag == .macos and target.result.cpu.arch == .aarch64) or
        (target.result.os.tag == .linux and
            target.result.cpu.arch == .x86_64 and target.result.abi == .musl);
    if (!supported) @panic("native product supports aarch64-macos and x86_64-linux-musl");
    const optimize = modules.native.optimize orelse .safe;
    const assets = switch (options.application) {
        .source => |source| generate(b, modules, source),
        .emitted => |assets| assets,
    };

    const types = b.createModule(.{
        .root_source_file = assets.types,
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{
            .name = "protean_contracts",
            .module = modules.native_contracts,
        }, .{ .name = "protean", .module = modules.native_protean } },
    });
    const environment = b.createModule(.{
        .root_source_file = options.environment,
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "protean_native", .module = modules.native },
            .{ .name = "application_types", .module = types },
            .{ .name = "protean_contracts", .module = modules.native_contracts },
            .{ .name = "horos_data", .module = modules.native_data },
        },
    });
    const manifest_file = createManifest(b, modules, options.name, assets, target, optimize);

    const root = b.createModule(.{
        .root_source_file = options.entry orelse modules.root.path(b, "runtime/native/entry.zig"),
        .target = target,
        .optimize = optimize,
        .strip = modules.native_direct or (!modules.reference_product and optimize != .debug),
        .imports = &.{
            .{ .name = "protean_native", .module = modules.native },
            .{ .name = "protean_launch", .module = modules.launch },
            .{ .name = "environment", .module = environment },
            .{ .name = "application_types", .module = types },
            .{ .name = "protean_contracts", .module = modules.native_contracts },
        },
    });
    root.addAnonymousImport("native_image", .{ .root_source_file = assets.image });
    root.addAnonymousImport("native_application", .{ .root_source_file = assets.application });
    root.addAnonymousImport("native_manifest", .{ .root_source_file = manifest_file });
    const product_backend: ?bool = if (linuxX86(target)) true else null;
    const executable = b.addExecutable(.{
        .name = options.name,
        .root_module = root,
        .use_llvm = if (modules.native_direct) false else product_backend,
    });
    const install = b.addInstallArtifact(executable, .{});
    return .{
        .executable = executable,
        .install = install,
        .assets = assets,
        .manifest = manifest_file,
    };
}

pub fn createManifest(
    b: *std.Build,
    modules: Modules,
    name: []const u8,
    assets: Assets,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) std.Build.LazyPath {
    const manifest = b.addRunArtifact(modules.host_tool);
    manifest.addArg("manifest");
    manifest.has_side_effects = true;
    const inputs = b.addWriteFiles();
    manifest.setCwd(inputs.getDirectory());
    manifest.addFileArg2(inputs.addCopyFile(assets.image, "program.bpi3"), .{});
    manifest.addFileArg2(inputs.addCopyFile(assets.application, "application.json"), .{});
    const locks = modules.root.path(b, "conformance/protean");
    manifest.addFileArg2(inputs.addCopyFile(locks.path(b, "dependencies.lock.json"), "lock"), .{});
    const protean_license = inputs.addCopyFile(modules.root.path(b, "LICENSE"), "protean-license");
    manifest.addFileArg2(protean_license, .{});
    manifest.addFileArg2(inputs.addCopyFile(modules.kosmos_license, "kosmos-license"), .{});
    manifest.addFileArg2(inputs.addCopyFile(modules.horos_license, "horos-license"), .{});
    manifest.addDirectoryArg2(modules.sqlite_source, .{ .make_absolute = true });
    manifest.addArg("system");
    manifest.addArg(std.json.Stringify.valueAlloc(b.allocator, sqliteFlags(optimize), .{}) catch
        @panic("out of memory"));
    manifest.addArg("filesystem");
    manifest.addArg(b.fmt("agent-native-state/{d}", .{state_format}));
    manifest.addArgs(&.{
        target.result.zigTriple(b.allocator) catch @panic("out of memory"),
        @tagName(optimize),
    });
    // Always-run steps do not hash file arguments into their output directory
    // in Zig 0.17. Distinguish the named products even on the same target so
    // concurrent manifest writers cannot overwrite one another's output.
    const manifest_file = manifest.addOutputFileArg2(b.fmt("{s}-manifest.json", .{
        name,
    }), .{});
    const native_lock = locks.path(b, "native-dependencies.lock.json");
    manifest.addFileArg2(inputs.addCopyFile(native_lock, "native-lock"), .{});
    manifest.addFileArg2(.zig_exe, .{ .make_absolute = true });
    manifest.addDirectoryArg2(.zig_lib, .{ .make_absolute = true });

    for ([_][]const u8{ "sqlite3.o", "native_c.o", "native_c.c", "native_c.h" }) |file| {
        manifest.addFileArg2(inputs.addCopyFile(modules.clang_inputs.path(b, file), file), .{});
    }
    manifest.addArg(std.json.Stringify.valueAlloc(b.allocator, shimFlags(optimize), .{}) catch
        @panic("out of memory"));
    return manifest_file;
}

fn generate(b: *std.Build, modules: Modules, source: Source) Assets {
    const optimize = modules.protean.optimize orelse .safe;
    const types = b.createModule(.{
        .root_source_file = source.types,
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "protean_contracts", .module = modules.contracts },
            .{ .name = "protean", .module = modules.protean },
        },
    });
    const definition = b.createModule(.{
        .root_source_file = source.definition,
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "protean", .module = modules.protean },
            .{ .name = "horos", .module = modules.horos },
            .{ .name = "horos_data", .module = modules.data },
            .{ .name = "protean_contracts", .module = modules.contracts },
            .{ .name = "application_types", .module = types },
        },
    });
    const construction_module = b.createModule(.{
        .root_source_file = modules.root.path(b, "runtime/native/program_construction.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "protean", .module = modules.protean },
            .{ .name = "horos", .module = modules.horos },
            .{ .name = "horos_data", .module = modules.data },
            .{ .name = "protean_contracts", .module = modules.contracts },
        },
    });
    const emitter = b.addExecutable(.{
        .name = "protean-native-assets",
        .use_llvm = if (linuxX86(b.graph.host)) false else null,
        .root_module = b.createModule(.{
            .root_source_file = modules.root.path(b, "tools/native/emit.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "construction", .module = construction_module },
                .{ .name = "definition", .module = definition },
                .{ .name = "application_types", .module = types },
                .{ .name = "protean", .module = modules.protean },
                .{ .name = "horos", .module = modules.horos },
            },
        }),
    });
    const run = b.addRunArtifact(emitter);
    const image = run.addOutputFileArg2("program.bpi3", .{});
    const application = run.addOutputFileArg2("application.json", .{});
    run.addArgs(&.{ @tagName(source.contract), @tagName(source.objective) });
    return .{ .image = image, .application = application, .types = source.types };
}

fn linuxX86(target: std.Build.ResolvedTarget) bool {
    return target.result.os.tag == .linux and target.result.cpu.arch == .x86_64;
}
