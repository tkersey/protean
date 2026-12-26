const std = @import("std");
const c = @import("native_c");

pub fn child(
    io: std.Io,
    options: std.process.SpawnOptions,
) std.process.SpawnError!std.process.Child {
    c.protean_native_spawn_begin();
    defer c.protean_native_spawn_end();
    return std.process.spawn(io, options);
}
