var bias: u32 = 41;

export fn measure(value: u32) u32 {
    return value +% bias;
}
