pub export fn ratio(a: u32, b: u32, remainder: *u32) u32 {
    @setRuntimeSafety(false);
    remainder.* = a % b;
    return a / b;
}
