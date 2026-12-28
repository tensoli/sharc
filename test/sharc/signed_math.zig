pub export fn signedMath(a: i32, b: i32, amount: u32) i32 {
    const n: u5 = @truncate(amount);
    return (a *% b) >> n;
}
