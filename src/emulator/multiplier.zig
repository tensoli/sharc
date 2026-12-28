const Cpu = @import("cpu.zig").Cpu;
const isa = @import("../isa/instruction.zig");

pub fn setNegative(cpu: *Cpu, negative: bool) void {
    cpu.astat_other &= ~@as(u32, 64);
    if (negative) cpu.astat_other |= 64;
}

fn operand(word: u32, signed: bool) i80 {
    return if (signed) @as(i32, @bitCast(word)) else word;
}

fn product(cpu: *Cpu, c: isa.ExtendedCompute, acc: i80) i80 {
    const parallel = c.op == .mul_ssfr_add;
    const op: u11 = if (parallel) 0x179 else @backingInt(c.op);
    const x = operand(cpu.regs[if (parallel) c.x >> 2 else c.x], op & 16 != 0);
    const y = operand(cpu.regs[if (parallel) 4 + (c.x & 3) else c.y], op & 32 != 0);
    const fraction = op & 8 != 0;
    const signed = op & 48 != 0;
    var value = acc +% ((x * y) << @intFromBool(op & 56 == 56));
    if (op & 1 != 0) {
        const tail: u32 = @truncate(@as(u80, @bitCast(value)));
        value &= ~@as(i80, 0xffffffff);
        if (tail > 0x80000000 or (tail == 0x80000000 and value & 0x100000000 != 0)) value +%= 0x100000000;
    }
    const high = if (fraction) value >> 32 else value;
    const overflow = if (signed) high < -2147483648 or high > 2147483647 else high < 0 or high > 0xffffffff;
    const underflow = fraction and value & 0xffffffff != 0 and (high == 0 or (signed and high == -1));
    cpu.astat_other &= ~@as(u32, 0x3c0);
    setNegative(cpu, value < 0);
    if (overflow) {
        cpu.astat_other |= 128;
        cpu.stky |= 64;
    }
    if (underflow) {
        cpu.astat_other |= 256;
        cpu.stky |= 256;
    }
    return value;
}

pub fn fixed(cpu: *Cpu, c: isa.ExtendedCompute) void {
    const value = product(cpu, c, 0);
    const dst = if (c.op == .mul_ssfr_add) c.secondary else c.dst;
    cpu.regs[dst] = @truncate(@as(u80, @bitCast(if (c.op == .mul_sui) value else value >> 32)));
    cpu.reg_low[dst] = 0;
}

pub fn accumulator(cpu: *Cpu, c: isa.ExtendedCompute) !void {
    const ext = cpu.extended orelse return error.UnsupportedRegister;
    const dst = &cpu.regs[c.dst];
    const x = cpu.regs[c.x];
    const y = cpu.regs[c.y];
    switch (c.op) {
        .write_mr => {
            ext.mr[c.secondary] = if (c.secondary & 3 == 2) dst.* & 0xffff else dst.*;
            if (c.secondary & 3 == 1) ext.mr[c.secondary + 1] = if (dst.* >> 31 == 0) 0 else 0xffff;
        },
        .read_mr => {
            const word = ext.mr[c.secondary];
            dst.* = if (c.secondary & 3 == 2 and word & 0x8000 != 0) word | 0xffff0000 else word;
            cpu.reg_low[c.dst] = 0;
        },
        .sub_product => {
            const acc = (@as(u80, ext.mr[2]) << 64) | (@as(u80, ext.mr[1]) << 32) | ext.mr[0];
            const result = acc -% (@as(u80, x) * y);
            dst.* = @truncate(result);
            cpu.reg_low[c.dst] = 0;
            setNegative(cpu, result >> 79 != 0);
        },
        .mul_mr_uuf, .mac_mr_uuf, .mac_ssi, .mac_mr_ssi, .clear_mr, .mul_mr => {
            const acc = (@as(u80, ext.mr[2]) << 64) | (@as(u80, ext.mr[1]) << 32) | ext.mr[0];
            const value: u80 = switch (c.op) {
                .clear_mr => blk: {
                    cpu.astat_other &= ~@as(u32, 0x3c0);
                    break :blk 0;
                },
                .mul_mr_uuf, .mul_mr => @bitCast(product(cpu, c, 0)),
                else => @bitCast(product(cpu, c, @bitCast(acc))),
            };
            if (c.op == .mac_ssi) {
                dst.* = @truncate(value);
                cpu.reg_low[c.dst] = 0;
                return;
            }
            ext.mr[0] = @truncate(value);
            ext.mr[1] = @truncate(value >> 32);
            ext.mr[2] = @intCast(value >> 64);
        },
        else => unreachable,
    }
}
