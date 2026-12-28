noinline fn combine(x: u32, y: u32, z: u32) u32 {
    return (x -% y) ^ z;
}

pub export fn permute(a: u32, b: u32, c: u32) u32 {
    if (c == 0) return combine(b, a, a);
    if (c == 1) return combine(a +% b, a, b);
    return combine(c, a, b);
}
