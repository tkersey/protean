const native = @import("protean_native");

fn forge() bool {
    return native.tasks.test_realization != .core;
}

test {
    _ = &forge;
}
