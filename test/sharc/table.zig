const weights = [_]u32{ 3, 5, 11, 17 };
var state: extern struct { count: u32, sum: u32 } = .{ .count = 0, .sum = 12 };

export fn accumulate(index: usize) u32 {
    state.count +%= 1;
    const data: [*]const u32 = &weights;
    state.sum +%= data[index & 3];
    return state.count ^ state.sum;
}
