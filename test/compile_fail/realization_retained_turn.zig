const native = @import("protean_native");
const Service = native.tasks.Service(@import("realization_types.zig").Types);

fn forge(service: *Service) !bool {
    const root = service.active.?.driver.root;
    try root.begin(.{ .control = .none, .quantum = 0 });
    return try root.retainTurn(.{
        .execution = @splat(0),
        .custody = @splat(0),
        .publication = null,
    }) == null;
}

test {
    _ = &forge;
}
