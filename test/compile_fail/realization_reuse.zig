const native = @import("protean_native");
const Service = native.tasks.Service(@import("realization_types.zig").Types);

fn forge(service: *Service) !bool {
    return try service.residents.active.?.driver.root.reusable();
}

test {
    _ = &forge;
}
