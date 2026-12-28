pub export fn expression(a: u32, b: u32, c: u32) u32 {
    const sum = a +% b;
    return ((sum -% c) ^ (sum & 0x80000001)) | 0x20;
}
