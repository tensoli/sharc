pub export fn dot(a: [*]const f32, b: [*]const f32, count: usize) f32 {
    var sum: f32 = 0;
    var i: usize = 0;
    while (i < count) : (i +%= 1) sum += a[i] * b[i];
    return sum;
}
