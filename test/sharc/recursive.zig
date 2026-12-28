noinline fn sum(n: u32) u32 {
    if (n == 0) return 0;
    return n +% sum(n -% 1);
}

export fn triangular(n: u32) u32 {
    return sum(n);
}
