pub export fn adjusted(a: f32, b: f32, c: f32) f32 {
    @setRuntimeSafety(false);
    @setFloatMode(.optimized);
    const first = a + c;
    const second = b - c;
    const third = a * b;
    const fourth = b + c;
    const result = c / b;
    return result + first + second + third + fourth + a + b + c;
}
