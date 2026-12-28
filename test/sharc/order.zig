export fn order(a: f32, b: f32) i32 {
    if (a > b) return 1;
    if (a < b) return -1;
    if (a == b) return 0;
    return 2;
}
