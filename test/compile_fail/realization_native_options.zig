fn forge() bool {
    return @import("native_options").test_realization.len != 0;
}

test {
    _ = &forge;
}
