pub export fn accumulate(samples: [*]u32, count: u32, bias: u32) u32 {
    var i: u32 = 0;
    var total: u32 = 0;
    while (i < count) : (i +%= 1) {
        const value = samples[i] +% bias;
        samples[i] = value;
        total +%= value;
    }
    return total;
}
