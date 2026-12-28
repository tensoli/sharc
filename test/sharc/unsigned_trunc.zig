pub export fn unsignedTrunc(value: f32) u32 {
    @setRuntimeSafety(false);
    return @intFromFloat(value);
}
