export fn stride(values: [*]const u32, end: u32) u32 {
    var i: u32 = 0;
    var sum: u32 = 0;
    while (i < end) : (i +%= 2) sum +%= values[i];
    return sum;
}
