noinline fn increment(value: *u32, bias: u32) void {
    value.* +%= bias;
}

noinline fn recurse(n: u32) u32 {
    var local = n;
    increment(&local, 3);
    if (n == 0) return local;
    const child = recurse(n -% 1);
    increment(&local, child);
    return local;
}

pub export fn framed(n: u32) u32 {
    return recurse(n);
}
