pub export fn bulk(dst: *[32]u32, src: *[32]u32, value: u32) void {
    @setRuntimeSafety(false);
    @memcpy(dst, src);
    @memset(src, value);
}
