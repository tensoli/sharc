noinline fn subtract(a: u32, b: u32) u32 {
    return a -% b;
}

noinline fn combine(a: u32, b: u32, c: u32) u32 {
    const delta = subtract(b, a);
    return subtract(delta, c) ^ a;
}

pub export fn nested(a: u32, b: u32, c: u32) u32 {
    const saved = a +% b;
    const value = combine(c, a, b);
    return (saved ^ value) +% subtract(a, c);
}
