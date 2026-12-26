const native = @import("protean_native");
const Service = native.tasks.Service(@import("realization_types.zig").Types);

fn forge(service: *Service) !bool {
    const root = service.residents.active.?.driver.root;
    try root.begin(.{ .control = .none, .quantum = 0 });
    const retained = switch (try root.retainTurn(service.allocator, .{
        .execution = @splat(0),
        .custody = @splat(0),
        .publication = null,
    })) {
        .ok => |suspension| suspension,
        .refused => return error.PublicationRefused,
    };
    return retained == null;
}

test {
    _ = &forge;
}
