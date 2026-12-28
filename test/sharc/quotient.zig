pub export fn quotient(a: f32, b: f32) f32 {
    @setRuntimeSafety(false);
    @setFloatMode(.optimized);
    return a / b;
}
