const Pair = struct {
    sum: u32,
    total: u32,

    inline fn add(pair: *Pair, value: u32) void {
        pair.sum +%= value;
        pair.total +%= pair.sum;
    }
};

export fn accumulate(initial: u32, value: u32) u32 {
    var pair: Pair = undefined;
    pair.sum = initial;
    pair.total = 0;
    pair.add(value);
    pair.add(value);
    return pair.total;
}
