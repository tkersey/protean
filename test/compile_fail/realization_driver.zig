const evaluator = @import("protean_evaluator");

fn forge(driver: *evaluator.Driver) !bool {
    return try driver.realization() != .core;
}

test {
    _ = &forge;
}
