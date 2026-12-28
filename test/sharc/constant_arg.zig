noinline fn subtract(a: u32, b: u32) u32 {
    return a -% b;
}

export fn decrease(value: u32) u32 {
    return subtract(value, 37);
}
