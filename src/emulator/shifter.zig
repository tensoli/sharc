const std = @import("std");
const isa = @import("../isa/instruction.zig");
const Cpu = @import("cpu.zig").Cpu;

pub fn shift(x: u32, n: i32, arithmetic: bool) u32 {
    if (n >= 32) return 0;
    if (n >= 0) return x << @intCast(n);
    if (arithmetic) return @bitCast(@as(i32, @bitCast(x)) >> @intCast(@min(31, @abs(n))));
    return if (n <= -32) 0 else x >> @intCast(-n);
}

pub fn status(cpu: *Cpu, v: u32, overflow: bool, negative: bool) void {
    cpu.astat_other &= ~@as(u32, 0x3800);
    if (v == 0) cpu.astat_other |= 0x1000;
    if (overflow) cpu.astat_other |= 0x800;
    if (negative) cpu.astat_other |= 0x2000;
}

fn extract(x: u32, control: u32) u32 {
    const pos = control & 63;
    const len = (control >> 6) & 63;
    if (pos >= 32 or len == 0) return 0;
    const mask = @as(u32, 0xffffffff) >> @intCast(32 - @min(32, len));
    return (x >> @intCast(pos)) & mask;
}

fn bitMask(pos: u32) u32 {
    return if (pos < 32) @as(u32, 1) << @intCast(pos) else 0;
}

pub fn register(cpu: *Cpu, c: isa.ExtendedCompute) void {
    const x = cpu.regs[c.x];
    const y = cpu.regs[c.y];
    const amount: i32 = @bitCast(y);
    const result: u32 = switch (c.op) {
        .ashift => shift(x, amount, true),
        .or_shift => cpu.regs[c.dst] | shift(x, amount, false),
        .fext => extract(x, y),
        .exp => 1 -% @as(u32, @clz(if (x >> 31 != 0) ~x else x)),
        .leftz => @clz(x),
        .lefto => @clz(~x),
        .bset => x | bitMask(y),
        .bclr => x & ~bitMask(y),
        .btgl => x ^ bitMask(y),
        .btst => x & bitMask(y),
        else => unreachable,
    };
    const overflow = switch (c.op) {
        .ashift, .or_shift => amount > 0,
        .fext => (y & 63) + ((y >> 6) & 63) > 32,
        .leftz, .lefto => result == 32,
        .exp => false,
        .bset, .bclr, .btgl, .btst => y >= 32,
        else => unreachable,
    };
    status(cpu, result, overflow, c.op == .exp and x >> 31 != 0);
    if (c.op != .btst) {
        cpu.regs[c.dst] = result;
        cpu.reg_low[c.dst] = 0;
    }
}

pub fn immediate(cpu: *Cpu, s: isa.Shift) !void {
    const x = cpu.regs[s.x];
    const dst = &cpu.regs[s.dst];
    const amount: i8 = @bitCast(@as(u8, @truncate(s.immediate)));
    const bit = bitMask(s.immediate);
    const v: u32 = switch (s.op) {
        .lshift, .or_lshift => shift(x, amount, false),
        .ashift, .or_ashift => shift(x, amount, true),
        .rot => std.math.rotl(u32, x, @as(u5, @truncate(s.immediate))),
        .fext => extract(x, s.immediate),
        .fext_signed, .fdep, .fdep_signed, .or_fdep, .or_fdep_signed => blk: {
            const pos = s.immediate & 63;
            const len = s.immediate >> 6;
            if (pos >= 32 or len > 32 or len == 0) return error.UnsupportedShift;
            const mask = @as(u32, 0xffffffff) >> @as(u5, @intCast(32 - len));
            const extracting = s.op == .fext_signed;
            const signed = s.op == .fext_signed or s.op == .fdep_signed or s.op == .or_fdep_signed;
            const field = (if (extracting) x >> @intCast(pos) else x) & mask;
            const value = if (signed and field > mask >> 1) field | ~mask else field;
            break :blk if (extracting) value else value << @intCast(pos);
        },
        .bset => x | bit,
        .bclr => x & ~bit,
        .btgl => x ^ bit,
        .btst => x & bit,
    };
    const result = switch (s.op) {
        .or_lshift, .or_ashift, .or_fdep, .or_fdep_signed => dst.* | v,
        else => v,
    };
    const overflow = switch (s.op) {
        .lshift, .or_lshift, .ashift, .or_ashift => amount > 0,
        .rot => false,
        .bset, .bclr, .btgl, .btst => s.immediate >= 32,
        else => (s.immediate & 63) + (s.immediate >> 6) > 32,
    };
    status(cpu, result, overflow, false);
    if (s.op != .btst) {
        dst.* = result;
        cpu.reg_low[s.dst] = 0;
    }
}

test "register shifts use the full signed count and the original aliased operands" {
    const equal = std.testing.expectEqual;
    var cpu: Cpu = .{ .zero = true, .negative = true, .astat_other = 0x380a };
    cpu.regs[1] = 0x80000001;
    for ([_]i32{ -2147483648, -256, -32, -31, -1, 0, 1, 31, 32, 256, 2147483647 }, [_]u32{
        0xffffffff, 0xffffffff, 0xffffffff, 0xffffffff, 0xc0000000, 0x80000001, 2, 0x80000000, 0, 0, 0,
    }) |amount, expected| {
        cpu.regs[2] = @bitCast(amount);
        cpu.reg_low[2] = 255;
        register(&cpu, .{ .op = .ashift, .dst = 2, .x = 1, .y = 2 });
        try equal(expected, cpu.regs[2]);
        try equal(0, cpu.reg_low[2]);
        try equal(amount > 0, try @import("registers.zig").matches(&cpu, .sv));
        try equal(amount <= 0, try @import("registers.zig").matches(&cpu, .not_sv));
        try equal(expected == 0, cpu.astat_other & 0x1000 != 0);
        try equal(10, cpu.astat_other & ~@as(u32, 0x1800));
        try std.testing.expect(cpu.zero and cpu.negative);
    }
}

test "register bit operations preserve out-of-range operands and BTST never writes" {
    const equal = std.testing.expectEqual;
    var cpu: Cpu = .{};
    for ([_]u32{ 0, 1, 31, 32, 256, 0xffffffff }) |pos| {
        const mask: u32 = if (pos < 32) @as(u32, 1) << @intCast(pos) else 0;
        cpu.regs[1] = pos;
        cpu.regs[2] = 0;
        register(&cpu, .{ .op = .bset, .dst = 2, .x = 2, .y = 1 });
        try equal(mask, cpu.regs[2]);
        try equal(if (pos >= 32) @as(u32, 0x1800) else 0, cpu.astat_other);
        cpu.regs[0] = 17;
        cpu.reg_low[0] = 42;
        register(&cpu, .{ .op = .btst, .dst = 0, .x = 2, .y = 1 });
        try equal(17, cpu.regs[0]);
        try equal(42, cpu.reg_low[0]);
        try equal(if (pos >= 32) @as(u32, 0x1800) else 0, cpu.astat_other);
        cpu.regs[2] = 0xffffffff;
        register(&cpu, .{ .op = .bclr, .dst = 2, .x = 2, .y = 1 });
        try equal(~mask, cpu.regs[2]);
        register(&cpu, .{ .op = .btgl, .dst = 2, .x = 2, .y = 1 });
        try equal(0xffffffff, cpu.regs[2]);
    }
}

test "FEXT takes six-bit position and length and zero-fills off-scale bits" {
    var cpu: Cpu = .{};
    cpu.regs[1] = 0xabcdef01;
    for (0..64) |pos| {
        for (0..64) |len| {
            cpu.regs[2] = @intCast(0xfffff000 | (len << 6) | pos);
            register(&cpu, .{ .op = .fext, .dst = 2, .x = 1, .y = 2 });
            const mask = (@as(u64, 1) << @intCast(len)) - 1;
            const field = (@as(u64, cpu.regs[1]) >> @intCast(pos)) & mask;
            try std.testing.expectEqual(field, cpu.regs[2]);
            try std.testing.expectEqual(pos + len > 32, cpu.astat_other & 0x800 != 0);
            try std.testing.expectEqual(field == 0, cpu.astat_other & 0x1000 != 0);
        }
    }
}

test "EXP sign extends the normalization exponent and LEFTO reports full width" {
    var cpu: Cpu = .{};
    for ([_]u32{ 0, 1, 0x40000000, 0x80000000, 0xfffffff0, 0xffffffff }, [_]i32{ -31, -30, 0, 0, -27, -31 }, [_]u32{ 0, 0, 0, 1, 28, 32 }) |x, exponent, ones| {
        cpu.regs[1] = x;
        register(&cpu, .{ .op = .exp, .dst = 2, .x = 1, .y = 0 });
        try std.testing.expectEqual(exponent, @as(i32, @bitCast(cpu.regs[2])));
        try std.testing.expectEqual(x >> 31 != 0, cpu.astat_other & 0x2000 != 0);
        try std.testing.expectEqual(exponent == 0, cpu.astat_other & 0x1000 != 0);
        register(&cpu, .{ .op = .lefto, .dst = 2, .x = 1, .y = 0 });
        try std.testing.expectEqual(ones, cpu.regs[2]);
        try std.testing.expectEqual(ones == 32, cpu.astat_other & 0x800 != 0);
        try std.testing.expectEqual(0, cpu.astat_other & 0x2000);
    }
}
