const Cpu = @import("cpu.zig").Cpu;
const isa = @import("../isa/instruction.zig");
const std = @import("std");

pub const Extended = struct {
    decode_cache: ?@import("decode_cache.zig").Cache = null,
    bus: ?*const @import("bus.zig").Bus = null,
    ustat: [2]u32 = .{ 0, 0 },
    outer: [5]@import("cpu.zig").Loop = undefined,
    outer_count: usize = 0,
    pm: []u48,
    px: u48 = 0,
    lcntr: u32 = 0,
    mr: [8]u32 = @splat(0),
    length: [16]u32 = @splat(0),
    base: [16]u32 = @splat(0),
    alternate: [80]u32 = @splat(0),
    alternate_low: [16]u8 = @splat(0),
    selected: u32 = 0,
    status: [5][2]u32 = undefined,
    depth: usize = 0,
    bus_master: bool = true,
    allow_cache_sequence: bool = false,
    cache_approximations: usize = 0,

    pub fn activate(self: *Extended, regs: *[48]u32, mode: u32) void {
        var low: [16]u8 = @splat(0);
        self.activateWide(regs, &low, mode);
    }

    pub fn activateWide(self: *Extended, regs: *[48]u32, low: *[16]u8, mode: u32) void {
        const change = (self.selected ^ mode) & 0x4fc;
        if (change == 0) return;
        self.selected = mode;
        if (change & 4 != 0) {
            for (0..3) |i| std.mem.swap(u32, &self.mr[i], &self.mr[4 + i]);
        }
        for (0..16) |i| {
            if (change & @as(u32, if (i < 8) 1024 else 128) != 0) {
                std.mem.swap(u32, &regs[i], &self.alternate[i]);
                std.mem.swap(u8, &low[i], &self.alternate_low[i]);
            }
            if (change & ([_]u32{ 16, 8, 64, 32 })[i / 4] != 0) {
                for ([_]usize{ 16, 32 }) |j| std.mem.swap(u32, &regs[i + j], &self.alternate[i + j]);
                std.mem.swap(u32, &self.length[i], &self.alternate[i + 48]);
                std.mem.swap(u32, &self.base[i], &self.alternate[i + 64]);
            }
        }
    }
};

pub fn read(self: *const Cpu, reg: u8) !u32 {
    return switch (reg) {
        0...47 => self.regs[reg],
        0x30...0x3f => (self.extended orelse return error.UnsupportedRegister).length[reg & 15],
        0x40...0x4f => (self.extended orelse return error.UnsupportedRegister).base[reg & 15],
        0x63 => self.pc,
        0x64 => if (self.depth > 0) self.stack[self.depth - 1] else error.StackUnderflow,
        0x65 => @intCast(self.depth),
        0xdc => @as(u16, @truncate((self.extended orelse return error.UnsupportedRegister).px)),
        0xdd => @truncate((self.extended orelse return error.UnsupportedRegister).px >> 16),
        0x70, 0x71 => (self.extended orelse return error.UnsupportedRegister).ustat[reg - 0x70],
        0x79 => self.irptl,
        0x7a => self.mode2,
        0x7b => self.mode1,
        0x7c => self.astat_other | @as(u32, @intFromBool(self.zero)) | (@as(u32, @intFromBool(self.negative)) << 2),
        0x7d => self.imask,
        0x66 => if (self.loop) |l| l.end else 0,
        0x67 => if (self.loop) |l| l.remaining else 0,
        0x68 => (self.extended orelse return error.UnsupportedRegister).lcntr,
        0x7e => if (self.extended != null and self.loop == null) self.stky | 0x4000000 else self.stky,
        0x7f => if (self.interrupt) |irq| irq.mask else 0,
        else => error.UnsupportedRegister,
    };
}

pub fn write(self: *Cpu, reg: u8, value: u32) !void {
    switch (reg) {
        0...47 => {
            self.regs[reg] = value;
            if (reg < 16) self.reg_low[reg] = 0;
        },
        0x30...0x3f => (self.extended orelse return error.UnsupportedRegister).length[reg & 15] = value,
        0x40...0x4f => {
            (self.extended orelse return error.UnsupportedRegister).base[reg & 15] = value;
            self.regs[16 + (reg & 15)] = value;
        },
        0xdc, 0xdd => {
            const ext = self.extended orelse return error.UnsupportedRegister;
            ext.px = if (reg == 0xdd) (@as(u48, value) << 16) | (ext.px & 0xffff) else (ext.px & 0xffffffff0000) | (value & 0xffff);
        },
        0x70, 0x71 => (self.extended orelse return error.UnsupportedRegister).ustat[reg - 0x70] = value,
        0x64 => {
            if (self.loop) |*loop| {
                loop.start = @truncate(value);
            } else if (self.depth != 0) {
                self.stack[self.depth - 1] = @truncate(value);
            } else return error.StackUnderflow;
        },
        0x79 => self.irptl = value,
        0x7a => self.mode2 = value,
        0x7b => self.mode1 = value,
        0x7c => {
            self.zero = value & 1 != 0;
            self.negative = value & 4 != 0;
            self.astat_other = value & ~@as(u32, 5);
        },
        0x7d => self.imask = value,
        0x7e => self.stky = value,
        0x68 => (self.extended orelse return error.UnsupportedRegister).lcntr = value,
        else => return error.UnsupportedRegister,
    }
}

pub fn matches(self: *const Cpu, cond: isa.Condition) !bool {
    return switch (cond) {
        .always => true,
        .eq => self.zero,
        .ne => !self.zero,
        .lt => self.negative,
        .ge => !self.negative,
        .le => self.negative or self.zero,
        .gt => !self.negative and !self.zero,
        .ac, .not_ac => (self.astat_other & 8 != 0) == (cond == .ac),
        .av, .not_av => (self.astat_other & 2 != 0) == (cond == .av),
        .mv, .not_mv => (self.astat_other & 128 != 0) == (cond == .mv),
        .ms, .not_ms => (self.astat_other & 64 != 0) == (cond == .ms),
        .sv, .not_sv => (self.astat_other & 0x800 != 0) == (cond == .sv),
        .sz, .not_sz => (self.astat_other & 0x1000 != 0) == (cond == .sz),
        .tf, .not_tf => (self.astat_other & 0x40000 != 0) == (cond == .tf),
        .bm, .not_bm => ((self.extended orelse return error.UnsupportedCondition).bus_master and self.mode1 & 0x60000 == 0) == (cond == .bm),
        else => error.UnsupportedCondition,
    };
}
