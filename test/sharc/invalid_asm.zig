export fn invalid() void {
    asm volatile ("BIT SET MODE1 0x1000; NOP");
}
