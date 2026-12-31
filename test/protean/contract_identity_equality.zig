const contracts = @import("protean_contracts");

const Held = struct { target: *const u8 };

comptime {
    const value: u8 = 0;
    _ = contracts.eql(Held{ .target = &value }, Held{ .target = &value });
}
