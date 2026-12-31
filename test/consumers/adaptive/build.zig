//! The real downstream API, selecting the single supported application.
const std = @import("std");
const protean_build = @import("protean");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const kosmos = b.option(
        std.Build.LazyPath,
        "kosmos-source",
        "Authenticated Kosmos source",
    ) orelse @panic("provide -Dkosmos-source");
    const sqlite = b.option(
        std.Build.LazyPath,
        "sqlite-source",
        "Authenticated SQLite source",
    ) orelse @panic("provide -Dsqlite-source");
    const dependency = b.dependency("protean", .{
        .target = target,
        .optimize = optimize,
        .@"kosmos-source" = kosmos,
        .@"sqlite-source" = sqlite,
    });
    const surface = b.addTest(.{
        .use_llvm = if (b.graph.host.result.os.tag == .linux and
            b.graph.host.result.cpu.arch == .x86_64) false else null,
        .root_module = b.createModule(.{
            .root_source_file = b.path("package_surface.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "protean", .module = dependency.module("protean_host_authoring") },
                .{ .name = "horos", .module = dependency.module("horos_host_authoring") },
            },
        }),
    });
    const surface_run = b.addRunArtifact(surface);
    surface_run.has_side_effects = true;
    b.getInstallStep().dependOn(&surface_run.step);
    const choice = b.option(Choice, "choice", "Compilation witness") orelse .omitted;
    if (choice != .omitted) {
        const assets = checkAssets(b, dependency, choice, surface.root_module);
        if (choice == .ordinary) {
            assets.dependOn(&surface_run.step);
            b.default_step = assets;
        }
        return;
    }
    const product = protean_build.addNativeSystem(b, dependency, .{
        .name = "protean",
        .entry = b.path("entry.zig"),
        .application = .{ .source = .{
            .definition = dependency.path("examples/adaptive/definition.zig"),
            .types = dependency.path("examples/adaptive/types.zig"),
        } },
        .environment = dependency.path("examples/adaptive/environment.zig"),
    });
    _ = installAssets(b, product.assets);
}

const Choice = enum { omitted, defaults, ordinary, bad_contract, bad_objective };

fn checkAssets(
    b: *std.Build,
    dependency: *std.Build.Dependency,
    choice: Choice,
    observer: *std.Build.Module,
) *std.Build.Step {
    const host = dependency.builder.modules.getPtr("protean_host_authoring").?;
    const original = host.*;
    defer host.* = original;
    const ordinary = choice == .ordinary;
    if (ordinary) host.* = observer;
    const product = protean_build.addNativeSystem(b, dependency, .{
        .name = "fixture",
        .environment = dependency.path("examples/adaptive/environment.zig"),
        .application = .{ .source = .{
            .definition = if (ordinary)
                b.path("ordinary.zig")
            else
                dependency.path("examples/adaptive/definition.zig"),
            .types = if (ordinary)
                b.path("ordinary_types.zig")
            else
                dependency.path("examples/adaptive/types.zig"),
            .contract = if (ordinary or choice == .bad_contract) .semantic else .structural,
            .objective = if (ordinary or choice == .bad_objective) .size else .balanced,
        } },
    });
    return installAssets(b, product.assets);
}

fn installAssets(b: *std.Build, assets: protean_build.NativeAssets) *std.Build.Step {
    const check = b.step("assets", "Install only the emitted assets");
    check.dependOn(&b.addInstallFile(assets.image, "program.bpi3").step);
    check.dependOn(&b.addInstallFile(assets.application, "application.json").step);
    return check;
}
