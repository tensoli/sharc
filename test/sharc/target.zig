const builtin = @import("builtin");
const std = @import("std");

comptime {
    std.debug.assert(builtin.cpu.arch == .sharc);
    std.debug.assert(std.mem.eql(u8, builtin.cpu.model.name, "adsp21065l"));
    std.debug.assert(builtin.os.tag == .freestanding);
    std.debug.assert(builtin.target.ofmt == .raw);
    std.debug.assert(builtin.cpu.arch.endian() == .little);
    std.debug.assert(@bitSizeOf(usize) == 32);
    std.debug.assert(@sizeOf(*u32) == 4);
    std.debug.assert(@sizeOf([2]u32) == 8);
    std.debug.assert(builtin.zig_backend == .stage2_sharc);
}

export fn add(a: u32, b: u32) u32 {
    return a +% b;
}
