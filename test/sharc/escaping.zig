noinline fn read(ptr: *const *u32) u32 {
    return ptr.*.*;
}

inline fn inspect(ptr: *u32) u32 {
    return read(&ptr) +% ptr.*;
}

export fn twice(value: u32) u32 {
    var local = value;
    return inspect(&local);
}
