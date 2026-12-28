pub export fn divide(a: i32, b: i32, remainder: *i32) i32 {
    @setRuntimeSafety(false);
    remainder.* = @rem(a, b);
    return @divTrunc(a, b);
}
