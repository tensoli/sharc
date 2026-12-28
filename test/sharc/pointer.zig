export fn replace(ptr: *i32, src: [*]const i32, index: u32) i32 {
    const old = ptr.*;
    const cursor = src + index;
    ptr.* = (cursor - 1)[0] -% cursor[1];
    return old;
}
