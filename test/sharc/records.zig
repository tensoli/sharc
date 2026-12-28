pub const Sample = extern struct {
    id: u32,
    bins: [3]u32,
    gain: f32,
    offset: i32,
    total: u32,
};

pub export fn updateSample(samples: [*]Sample, index: usize, bias: u32) u32 {
    const sample = &samples[index];
    sample.bins[1] +%= bias;
    sample.total = sample.id +% sample.bins[1] +% sample.bins[2];
    return sample.total;
}
