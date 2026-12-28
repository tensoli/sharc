const Cpu = @import("cpu.zig").Cpu;

pub fn unpack(cpu: *Cpu) !void {
    const dm = cpu.dm;
    const ext = cpu.extended.?;
    if (dm.len < 0x48 or dm[0x46] != 1 or dm[0x41] > 1 or dm[0x47] != 3 * @as(u64, dm[0x42])) return error.UnsupportedDescriptor;
    var src = dm[0x45];
    var dest = dm[0x40];
    if (dm[0x42] > ext.pm.len) return error.ProgramBounds;
    for (0..dm[0x42]) |_| {
        if (dest >= ext.pm.len) return error.ProgramBounds;
        var word: u48 = 0;
        inline for (0..3) |i| {
            const mapped = if (ext.bus) |bus| try bus.access(bus.context, src, null) else null;
            const value = mapped orelse if (src < dm.len) dm[src] else return error.DataBounds;
            word |= @as(u48, value & 65535) << (16 * i);
            src +%= 1;
        }
        ext.pm[dest] = word;
        dest +%= dm[0x41];
    }
    dm[0x45] = src;
    dm[0x40] = dest;
    dm[0x42] = 0;
    dm[0x47] = 0;
    cpu.irptl |= 0x10000;
}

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
