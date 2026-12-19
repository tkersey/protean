const native = @import("protean_native");
const evaluator = @import("protean_evaluator");
const Service = native.tasks.Service(@import("realization_types.zig").Types);

fn forge(service: *Service) bool {
    const witness: *evaluator.Witness = @ptrCast(service.roots);
    return witness.realization() != .core;
}

test {
    _ = &forge;
}
