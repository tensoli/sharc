const sharc = @import("std").sharc;
const chip = sharc.adsp21065l;

export fn setup() void {
    sharc.clearBits(.mode1, chip.Mode1.interrupt_enable);
    sharc.clearBits(.imask, chip.Interrupt.sport1_receive);
    sharc.clearBits(.irptl, chip.Interrupt.sport1_receive);
    sharc.setBits(.imask, chip.Interrupt.sport1_receive);
    sharc.setBits(.mode1, chip.Mode1.interrupt_enable);
    sharc.setBits(.mode2, chip.Mode2.timer1_pwm_output);
    sharc.clearBits(.stky, chip.Stky.timer1_expired);
    sharc.setBits(.astat, chip.Astat.flag0);
    sharc.clearBits(.astat, chip.Astat.flag0);
    sharc.nop();
}
