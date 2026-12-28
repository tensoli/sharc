export fn range(values: [*]const u32, start: u32, end: u32) u32 {
    var i = start;
    var sum: u32 = 0;
    while (i < end) : (i +%= 1) sum +%= values[i];
    return sum ^ i;
}
