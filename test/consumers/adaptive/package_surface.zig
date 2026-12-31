const protean = @import("protean");

comptime {
    for (.{
        "react",    "conversation", "decision",      "observation",    "scopes",            "sets",
        "approval", "deliberation", "clarification", "value_equality", "authoring_imports",
    }) |name| {
        if (@hasDecl(protean, name)) @compileError("retired Protean export: " ++ name);
    }
    for (.{
        "Context",
        "system",
        "compile",
        "participant",
        "responders",
        "adaptive_controls",
    }) |name| {
        if (!@hasDecl(protean, name)) @compileError("missing adaptive Protean export: " ++ name);
    }
}

test "exported package retains only supported adaptive entry points" {}

pub const contracts = protean.contracts;
pub const system = protean.system;
pub const Context = protean.Context;

pub fn compileObserved(
    allocator: @import("std").mem.Allocator,
    comptime System: type,
    options: protean.CompileOptions,
) !@import("horos").source.Compiled {
    if (options.horos_options.contract != .semantic) return error.LostContract;
    if (options.horos_options.objective != .size) return error.LostObjective;
    return protean.compileObserved(allocator, System, options);
}
