const evaluator = @import("protean_evaluator");

fn forge() bool {
    return evaluator.product_realization != .core;
}

export fn control() bool {
    return forge();
}
