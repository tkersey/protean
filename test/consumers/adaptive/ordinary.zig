const protean = @import("protean");
const horos = @import("horos");
const types = @import("application_types");

pub const resources = .{};
pub const capabilities = .{};
pub const System = protean.system(.{
    .InitialArgs = types.Input,
    .Result = types.Output,
    .Failure = types.Failure,
    .application = @This(),
});

pub fn emit(context: protean.Context) !horos.source.Module {
    const b = context.builder;
    const number = try b.scalar(types.Input);
    const entry = try b.declare(&.{number}, number, &.{}, &.{});
    try b.define(entry, try b.pure(try b.reference(b.parameter(entry, 0))));
    return b.module(entry, try b.scalar(types.Failure));
}
