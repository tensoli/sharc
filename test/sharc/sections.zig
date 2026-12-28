var buffer: [819202]u32 = undefined;

noinline fn store(value: u32) linksection(".internal") void {
    const dest: *volatile u32 = &buffer[0];
    dest.* = value;
}

export fn receive() linksection(".vectors.sport1") callconv(.sharc_interrupt) void {
    store(1);
}
