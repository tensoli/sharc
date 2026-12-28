noinline fn update(pair: *[2]u32, bias: u32) void {
    pair[1] = pair[0] +% bias;
}

pub export fn scratch(initial: u32, bias: u32, count: u32) u32 {
    var pair: [2]u32 = undefined;
    pair[0] = initial;
    var i: u32 = 0;
    while (i < count) : (i +%= 1) {
        update(&pair, bias);
        pair[0] = pair[1] ^ i;
    }
    return pair[0];
}
