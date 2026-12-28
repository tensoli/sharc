pub const Iop = enum(u32) {
    wait = 0x02,
    msgr2 = 0x0a,
    msgr7 = 0x0f,
    dmac0 = 0x1c,
    tperiod0 = 0x28,
    tcount0 = 0x2a,
    tperiod1 = 0x2b,
    tcount1 = 0x2d,
    ioctl = 0x2e,
    iostat = 0x2f,
    ii8 = 0x40,
    im8 = 0x41,
    c8 = 0x42,
    ei8 = 0x45,
    em8 = 0x46,
    ec8 = 0x47,
    cp2 = 0x6b,
    cp6 = 0x7b,
    stctl1 = 0xf0,
    srctl1 = 0xf1,
    tdiv1 = 0xf4,
    rdiv1 = 0xf6,
};

pub const Processor = enum(u32) { dsp1 = 0x100, dsp2 = 0x200 };

pub fn peerAddress(comptime processor: Processor, comptime register: Iop) u32 {
    return @backingInt(processor) + @backingInt(register);
}

pub const Mode1 = struct {
    pub const interrupt_enable: u32 = 1 << 12;
};

pub const Mode2 = struct {
    pub const irq2_edge: u32 = 1 << 2;
    pub const timer0_enable: u32 = 1 << 5;
    pub const timer0_pwm_output: u32 = 1 << 7;
    pub const timer1_enable: u32 = 1 << 11;
    pub const timer1_pwm_output: u32 = 1 << 12;
    pub const flag0_output: u32 = 1 << 15;
};

pub const Astat = struct {
    pub const flag0: u32 = 1 << 19;
};

pub const Gpio = struct {
    pub const flag7: u32 = 1 << 3;
    pub const flag8: u32 = 1 << 4;
    pub const flag9: u32 = 1 << 5;
};

pub const Stky = struct {
    pub const timer0_expired: u32 = 1 << 13;
    pub const timer1_expired: u32 = 1 << 15;
};

pub const Interrupt = struct {
    pub const irq2: u32 = 1 << 6;
    pub const sport1_receive: u32 = 1 << 11;
};

pub const Dma = struct {
    pub const enable: u32 = 1 << 0;
    pub const transmit: u32 = 1 << 2;
    pub const master: u32 = 1 << 9;
    pub const chain_interrupt: u32 = 1 << 17;
};

pub const Sport = struct {
    pub const enable_a: u32 = 1 << 0;
    pub const internal_clock: u32 = 1 << 10;
    pub const require_frame_sync: u32 = 1 << 13;
    pub const active_low_frame_sync: u32 = 1 << 16;
    pub const late_frame_sync: u32 = 1 << 17;
    pub const dma_a: u32 = 1 << 18;
    pub const chain_a: u32 = 1 << 19;

    pub fn wordLength(comptime bits: u6) u32 {
        if (bits < 3 or bits > 32) @compileError("SPORT word length must be 3 to 32 bits");
        return @as(u32, bits - 1) << 4;
    }

    pub fn dividers(clock: u16, frame_sync: u16) u32 {
        return @as(u32, frame_sync) << 16 | clock;
    }
};

pub const Wait = struct {
    pub const Bank = enum(u5) { external0 = 0, external1 = 5, external2 = 10, external3 = 15, remote = 20 };
    pub const Mode = enum(u32) { external = 0, internal = 1, both = 2, either = 3 };
    pub const dma_handshake_idle: u32 = 1 << 29;

    pub fn bank(comptime target: Bank, comptime mode: Mode, comptime cycles: u3) u32 {
        if (cycles == 7) @compileError("WAIT supports up to six wait states");
        const encoded: u32 = if (cycles == 0) 7 else cycles;
        return (encoded << 2 | @backingInt(mode)) << @backingInt(target);
    }
};
