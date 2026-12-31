const contracts = @import("protean_contracts");

comptime {
    const Choice = union(enum) { empty: void, schema: type };
    const value: Choice = .empty;
    _ = contracts.eql(value, value);
}
