export fn truncate(value: f32) i32 {
    @setRuntimeSafety(false);
    return @intFromFloat(value);
}
