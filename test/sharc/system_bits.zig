export fn setup() void {
    asm volatile ("BIT CLEAR MODE1 0x1000");
    asm volatile ("BIT CLEAR IMASK 0x800");
    asm volatile ("BIT CLEAR IRPTL 0x800");
    asm volatile ("BIT SET IMASK 2048");
    asm volatile ("BIT SET MODE1 0x1000");
    asm volatile ("BIT SET MODE2 0x1000");
    asm volatile ("BIT CLEAR STKY 0x8000");
    asm volatile ("BIT SET ASTAT 0x80000");
    asm volatile ("BIT CLEAR ASTAT 0x80000");
    asm volatile ("NOP");
}
