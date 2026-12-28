pub export fn extend(a: i32, b: u32) i32 {
    const lo: i8 = @truncate(a);
    const hi: u16 = @truncate(b >> 16);
    return @as(i32, lo) +% @as(i32, hi);
}
