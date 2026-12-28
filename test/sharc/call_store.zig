noinline fn put(dst: *u32, value: u32) void {
    dst.* = value;
}

export fn replace(ptr: *u32, value: u32) u32 {
    const previous = ptr.*;
    put(ptr, value);
    return previous ^ ptr.*;
}
