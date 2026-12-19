//! Shared executable front end. Application code supplies only compiled adapters.
const std = @import("std");
const native = @import("protean_native");
const environment = @import("environment");
const types = @import("application_types");

pub fn main(init: std.process.Init) u8 {
    return native.run(types, environment, @import("protean_launch"), init, .{
        .image = @embedFile("native_image"),
        .application = @embedFile("native_application"),
        .manifest = @embedFile("native_manifest"),
    }) catch |err| native.reportFailure(err);
}
