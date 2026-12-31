const std = @import("std");
const horos = @import("horos");
const protean = @import("protean");
const kosmos = @import("kosmos");
const witness = @import("callable.zig");
const invocation = @import("invocation.zig");

test "static-code callable preserves actual Kosmos observations and branch work" {
    const allocator = std.testing.allocator;
    var prior_functions: ?usize = null;
    var prior_schemas: ?usize = null;
    for ([_]usize{ 1, 8, 64 }) |count| {
        var raw_builder = horos.source.Builder.init(allocator);
        defer raw_builder.deinit();
        var protean_builder = horos.source.Builder.init(allocator);
        defer protean_builder.deinit();
        var raw_registry = protean.admission.Registry.init(allocator);
        defer raw_registry.deinit();
        var protean_registry = protean.admission.Registry.init(allocator);
        defer protean_registry.deinit();
        const original = try witness.build(&raw_builder, &raw_registry, .interned, count);
        const changed = try witness.build(&protean_builder, &protean_registry, .static_code, count);
        try std.testing.expectError(
            error.SpeculativeEffect,
            protean.admission.verify(allocator, original, &raw_registry),
        );
        try protean.admission.verify(allocator, changed, &protean_registry);
        var raw = try horos.program.compile(allocator, original);
        defer raw.deinit();
        var selected = try horos.program.compile(allocator, changed);
        defer selected.deinit();
        const raw_stats = try observe(allocator, raw.image());
        const selected_stats = try observe(allocator, selected.image());
        try std.testing.expect(selected_stats.transitions > 0);
        try std.testing.expectEqual(count, selected_stats.multi_templates);
        try std.testing.expectEqual(count * 2, selected_stats.branch_activations);
        try std.testing.expectEqual(raw_stats.transitions, selected_stats.transitions);
        try std.testing.expectEqual(raw_stats.multi_templates, selected_stats.multi_templates);
        try std.testing.expectEqual(
            raw_stats.branch_activations,
            selected_stats.branch_activations,
        );
        if (prior_functions) |expected| try std.testing.expectEqual(
            expected,
            selected.program.functions.len,
        );
        if (prior_schemas) |expected| try std.testing.expectEqual(
            expected,
            selected.program.schemas.len,
        );
        prior_functions = selected.program.functions.len;
        prior_schemas = selected.program.schemas.len;
        std.debug.print("callable installs={d} original_bytes={d} selected_bytes={d} " ++
            "functions={d} schemas={d} transitions={d} templates={d} branches={d}\n", .{
            count,
            try horos.data.program_image.encodedLength(raw.image()),
            try horos.data.program_image.encodedLength(selected.image()),
            selected.program.functions.len,
            selected.program.schemas.len,
            selected_stats.transitions,
            selected_stats.multi_templates,
            selected_stats.branch_activations,
        });
    }
}

fn observe(
    allocator: std.mem.Allocator,
    compiled: horos.data.program_image.Image,
) !kosmos.Diagnostics.Statistics {
    const image = try horos.data.program_image.encodeAlloc(allocator, compiled);
    defer allocator.free(image);
    var program = try invocation.Program.init(allocator, image);
    defer program.deinit();
    var session = try invocation.Execution.start(&program, allocator, &.{});
    defer session.deinit();
    try kosmos.Diagnostics.observeStatistics(program.host, session.resident);
    const outcome = try session.run(std.math.maxInt(u64));
    try std.testing.expect(outcome == .completed);
    try std.testing.expectEqualSlices(u8, &.{}, outcome.completed);
    return kosmos.Diagnostics.statistics(program.host, session.resident);
}
