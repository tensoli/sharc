export fn scale(divisor: u32, remainder: *u32) u32 {
    @setRuntimeSafety(false);
    remainder.* = 65 % divisor;
    return 64 / divisor;
}
