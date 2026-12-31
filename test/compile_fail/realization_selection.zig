const evaluator = @import("protean_evaluator");

fn forge() bool {
    return evaluator.test_selection != .core;
}

test {
    _ = &forge;
}
