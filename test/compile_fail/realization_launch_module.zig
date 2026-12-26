const launch = @import("protean_launch");

fn forge() bool {
    return launch.product_realization != .core;
}

export fn control() bool {
    return forge();
}
