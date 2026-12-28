pub const adsp21065l = @import("sharc/adsp21065l.zig");

pub const Register = enum(u32) {
    irptl = 9,
    mode2 = 10,
    mode1 = 11,
    astat = 12,
    imask = 13,
    stky = 14,
};

extern fn __zig_sharc_set_bits(reg: u32, mask: u32) void;
extern fn __zig_sharc_clear_bits(reg: u32, mask: u32) void;
extern fn __zig_sharc_nop() void;

pub inline fn setBits(comptime reg: Register, comptime mask: u32) void {
    __zig_sharc_set_bits(@backingInt(reg), mask);
}

pub inline fn clearBits(comptime reg: Register, comptime mask: u32) void {
    __zig_sharc_clear_bits(@backingInt(reg), mask);
}

pub const nop = __zig_sharc_nop;
