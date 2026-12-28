const sharc = @import("std").sharc;

export fn setup() void {
    sharc.clearBits(.mode1, 0x1000);
    sharc.clearBits(.imask, 0x800);
    sharc.clearBits(.irptl, 0x800);
    sharc.setBits(.imask, 2048);
    sharc.setBits(.mode1, 0x1000);
    sharc.setBits(.mode2, 0x1000);
    sharc.clearBits(.stky, 0x8000);
    sharc.setBits(.astat, 0x80000);
    sharc.clearBits(.astat, 0x80000);
    sharc.nop();
}
