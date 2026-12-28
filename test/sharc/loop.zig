pub export fn sum(count: u32, limit: u32) u32 {
    var i: u32 = 0;
    var total: u32 = 0;
    while (i < count) : (i +%= 1) {
        if (i == limit) break;
        if (i & 1 == 0) continue;
        total +%= i;
    }
    return total;
}
