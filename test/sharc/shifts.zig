pub export fn shifts(a: u32, b: u32, amount: u32) u32 {
    const n: u5 = @truncate(amount);
    return (~(a *% b) << n) ^ (b >> n);
}
