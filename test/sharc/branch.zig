pub export fn difference(a: i32, b: i32) i32 {
    if (a == b) return 0;
    const result = if (a < b) b -% a else a -% b;
    return result +% 1;
}
