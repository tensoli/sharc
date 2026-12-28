pub fn copy(dm: []u32) !void {
    if (dm.len < 0x48) return error.DataBounds;
    const src: usize = dm[0x40];
    const dst: usize = dm[0x45];
    const count: usize = dm[0x42];
    if (dm[0x41] != 1 or dm[0x46] != 1 or dm[0x47] != count) return error.UnsupportedDescriptor;
    if (src + count > dm.len or dst + count > dm.len) return error.DataBounds;
    @memmove(dm[dst..][0..count], dm[src..][0..count]);
    dm[0x42] = 0;
    dm[0x47] = 0;
}
