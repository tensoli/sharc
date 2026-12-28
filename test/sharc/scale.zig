noinline fn scale(value: f32, offset: i32) f32 {
    const bias: f32 = @floatFromInt(offset);
    return @abs(value - bias) * 0.25;
}

export fn update(dst: *f32, value: f32, offset: i32) f32 {
    const adjusted = scale(value, offset);
    dst.* = adjusted;
    return -adjusted;
}
