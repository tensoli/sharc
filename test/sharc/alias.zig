comptime {
    @export(&reset, .{ .name = "_start_dsp1" });
}

export fn reset() void {}

export fn add(a: u32, b: u32) u32 {
    return a +% b;
}
