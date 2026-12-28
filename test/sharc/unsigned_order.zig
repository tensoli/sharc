pub export fn unsignedOrder(x: u32, y: u32) u32 {
    var result: u32 = 0;
    if (x < y) result |= 1;
    if (x <= y) result |= 2;
    if (x > y) result |= 4;
    if (x >= y) result |= 8;
    return result;
}
