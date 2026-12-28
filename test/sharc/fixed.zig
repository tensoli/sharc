export fn increment() u32 {
    const ptr: *volatile u32 = @ptrFromInt(12);
    const value = ptr.* +% 1;
    ptr.* = value;
    return value;
}
