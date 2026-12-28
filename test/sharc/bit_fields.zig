pub export fn fields(x: u32, y: i32) u32 {
    const low = (x >> 7) & 0x7ff;
    const high: u32 = @bitCast(y >> 19);
    return ((low | 0x80000000) ^ (high & 0xffffffdf)) ^ 0x10000;
}
