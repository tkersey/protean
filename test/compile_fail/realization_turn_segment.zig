const native = @import("protean_native");
const Service = native.tasks.Service(@import("realization_types.zig").Types);

fn forge(service: *Service) !bool {
    const turned = try service.residents.active.?.driver.root.complete(service.allocator, .{
        .control = .none,
        .quantum = 0,
    });
    return turned.segment != null;
}

test {
    _ = &forge;
}
