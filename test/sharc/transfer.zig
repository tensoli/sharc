inline fn dm(comptime address: usize) *volatile u32 {
    return @ptrFromInt(address * 4);
}

inline fn channel(comptime descriptor: usize, comptime data: usize, comptime chain: usize) void {
    const link = 0x20000 | (descriptor + 3);
    dm(descriptor).* = link;
    dm(descriptor + 1).* = 1;
    dm(descriptor + 2).* = 1;
    dm(descriptor + 3).* = data;
    dm(chain).* = link;
}

export fn configure(output: u32) void {
    dm(0xf4).* = 0x27000b;
    dm(0xf0).* = 0xf24f1;
    dm(0xf6).* = 0x27000b;
    dm(0xf1).* = 0xc24f1;
    channel(0xc043, 0xc0c0, 0x7b);
    channel(0xc04b, 0xc4e5, 0x6b);
    dm(0xc0c0).* = output;
    dm(0xc024).* = 0;
}

noinline fn complete(value: u32) void {
    dm(0xc024).* = value;
}

export fn received() callconv(.sharc_interrupt) void {
    complete(dm(0xc024).* +% 1);
}
