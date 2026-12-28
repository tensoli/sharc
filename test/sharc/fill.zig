pub export fn fill(dst: *[65536]f32, last: *[1]f32, value: f32) void {
    @memset(dst, value);
    @memset(last, value);
}
