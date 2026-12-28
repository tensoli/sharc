extern fn measure(value: u32) u32;
var samples: [3]u32 = @splat(0);

export fn _start_dsp1() void {
    samples[2] = measure(samples[0]);
}
