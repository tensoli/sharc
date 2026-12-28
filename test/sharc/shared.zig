var total: u32 = 7;

noinline fn update(delta: u32) u32 {
    total +%= delta;
    return total;
}

export fn subtract(value: u32) u32 {
    return update(0 -% value);
}

export fn read() u32 {
    return total;
}

export fn add(value: u32) u32 {
    return update(value);
}
