export fn update(ptr: *volatile u32, value: u32) u32 {
    _ = ptr.*;
    ptr.* = value;
    return ptr.*;
}
