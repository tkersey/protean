const native = @import("protean_native");
const Service = native.tasks.Service(@import("realization_types.zig").Types);

fn forge(service: *Service) !bool {
    return try service.active.?.driver.root.realization() != .core;
}

test {
    _ = &forge;
}
