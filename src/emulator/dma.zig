const Cpu = @import("cpu.zig").Cpu;

fn read(dm: []const u32, index: usize) u32 {
    return @atomicLoad(u32, &dm[index], .acquire);
}

fn write(dm: []u32, index: usize, value: u32) void {
    @atomicStore(u32, &dm[index], value, .release);
}

pub fn unpack(cpu: *Cpu) !void {
    const dm = cpu.dm;
    const ext = cpu.extended.?;
    if (dm.len < 0x48) return error.UnsupportedDescriptor;
    const count = read(dm, 0x42);
    const stride = read(dm, 0x41);
    if (read(dm, 0x46) != 1 or stride > 1 or read(dm, 0x47) != 3 * @as(u64, count)) return error.UnsupportedDescriptor;
    var src = read(dm, 0x45);
    var dest = read(dm, 0x40);
    if (count > ext.pm.len) return error.ProgramBounds;
    for (0..count) |_| {
        if (dest >= ext.pm.len) return error.ProgramBounds;
        var word: u48 = 0;
        inline for (0..3) |i| {
            const mapped = if (ext.bus) |bus| try bus.access(bus.context, src, null) else null;
            const value = mapped orelse if (src < dm.len) read(dm, src) else return error.DataBounds;
            word |= @as(u48, value & 65535) << (16 * i);
            src +%= 1;
        }
        @atomicStore(u48, &ext.pm[dest], word, .release);
        dest +%= stride;
    }
    write(dm, 0x45, src);
    write(dm, 0x40, dest);
    write(dm, 0x42, 0);
    write(dm, 0x47, 0);
    cpu.irptl |= 0x10000;
}

pub fn copy(dm: []u32) !void {
    if (dm.len < 0x48) return error.DataBounds;
    const src: usize = read(dm, 0x40);
    const dst: usize = read(dm, 0x45);
    const count: usize = read(dm, 0x42);
    if (read(dm, 0x41) != 1 or read(dm, 0x46) != 1 or read(dm, 0x47) != count) return error.UnsupportedDescriptor;
    if (count > dm.len or src > dm.len - count or dst > dm.len - count) return error.DataBounds;
    const reverse = dst > src and dst < src + count;
    for (0..count) |j| {
        const i = if (reverse) count - 1 - j else j;
        write(dm, dst + i, read(dm, src + i));
    }
    write(dm, 0x42, 0);
    write(dm, 0x47, 0);
}
