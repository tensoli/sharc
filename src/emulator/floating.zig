const std = @import("std");
const Cpu = @import("cpu.zig").Cpu;

pub fn mode(cpu: *const Cpu) u32 {
    return if (cpu.mode1_precision) cpu.delayed_rounding orelse cpu.mode1 else cpu.mode1 | 0x10000;
}

pub fn read(cpu: *const Cpu, i: u4) f128 {
    const word = cpu.regs[i];
    const exponent = (word >> 23) & 255;
    const low = if (mode(cpu) & 0x10000 == 0) cpu.reg_low[i] else 0;
    if (exponent == 0) return if (word >> 31 == 0) 0.0 else -0.0;
    if (exponent == 255) {
        if (low != 0) return std.math.nan(f128);
        return @as(f32, @bitCast(word));
    }
    return @bitCast((@as(u128, word >> 31) << 127) | (@as(u128, exponent + 16256) << 112) |
        (@as(u128, word & 0x7fffff) << 89) | (@as(u128, low) << 81));
}

pub fn add(a: f128, b: f128) f128 {
    const sum = a + b;
    if (!std.math.isFinite(sum) or a == 0 or b == 0) return sum;
    if ((sum == a or sum == b) and std.math.signbit(a) != std.math.signbit(b))
        return @bitCast(@as(u128, @bitCast(sum)) - 1);
    return sum;
}

fn pack(x: f128, single: bool, chop: bool) u40 {
    const bits: u128 = @bitCast(x);
    const sign = @as(u40, @intCast(bits >> 127)) << 39;
    var exponent = (bits >> 112) & 0x7fff;
    if (exponent == 0x7fff) return if (std.math.isNan(x)) 0xffffffffff else sign | 0x7f80000000;
    const shift: u7 = if (single) 89 else 81;
    const unit = @as(u128, 1) << shift;
    var fraction = bits & ((@as(u128, 1) << 112) - 1);
    const tail = fraction & (unit - 1);
    if (!chop and (tail > unit / 2 or (tail == unit / 2 and fraction & unit != 0))) fraction += unit;
    exponent += fraction >> 112;
    if (exponent <= 16256) return sign;
    if (exponent >= 16511) return sign | @as(u40, if (!chop) 0x7f80000000 else if (single) 0x7f7fffff00 else 0x7f7fffffff);
    return sign | @as(u40, @intCast((exponent - 16256) << 31)) |
        @as(u31, @truncate((fraction & ~(unit - 1)) >> 81));
}

pub fn result(cpu: *Cpu, dst: u4, value: f128, conversion: bool) u32 {
    const m = mode(cpu);
    const bits = pack(value, m & 0x10000 != 0 and !conversion, m & 0x8000 != 0);
    cpu.reg_low[dst] = @truncate(bits);
    return @intCast(bits >> 8);
}

fn store(cpu: *Cpu, dst: u4, value: f128, single: bool, multiply: bool) void {
    const bits = pack(value, single, mode(cpu) & 0x8000 != 0);
    const word: u32 = @intCast(bits >> 8);
    cpu.regs[dst] = word;
    cpu.reg_low[dst] = @truncate(bits);
    const magnitude = bits & 0x7fffffffff;
    const invalid = std.math.isNan(value);
    const overflow = std.math.isFinite(value) and (magnitude == 0x7f80000000 or @abs(value) >= 0x1p128);
    const underflow = value != 0 and magnitude == 0;
    if (multiply) {
        cpu.astat_other &= ~@as(u32, 0x3c0);
        if (value < 0) cpu.astat_other |= 64;
        if (invalid) cpu.astat_other |= 512;
        if (overflow) cpu.astat_other |= 128;
        if (underflow) cpu.astat_other |= 256;
        cpu.stky |= cpu.astat_other & 0x380;
    } else {
        cpu.zero = cpu.zero or magnitude == 0;
        cpu.negative = cpu.negative or value < 0;
        if (invalid) cpu.astat_other |= 32;
        if (overflow) cpu.astat_other |= 2;
        if (underflow) cpu.stky |= 1;
        cpu.stky |= cpu.astat_other & 0x22;
    }
}

pub fn alu(cpu: *Cpu, c: @import("../isa/instruction.zig").ExtendedCompute) void {
    const parallel = c.op == .mul_add_sub;
    const single = mode(cpu) & 0x10000 != 0;
    const a = read(cpu, if (parallel) 8 + (c.y >> 2) else c.x);
    const b = read(cpu, if (parallel) 12 + (c.y & 3) else c.y);
    cpu.astat_other = (cpu.astat_other & ~@as(u32, 0x3a)) | 0x400;
    cpu.zero = false;
    cpu.negative = false;
    if (parallel) {
        const product = read(cpu, c.x >> 2) * read(cpu, 4 + (c.x & 3));
        store(cpu, c.secondary, product, single, true);
    }
    const value = switch (c.op) {
        .fadd_sub, .mul_add_sub => blk: {
            store(cpu, if (parallel) c.difference else c.secondary, add(a, -b), single, false);
            break :blk add(a, b);
        },
        .fneg => -a,
        .rnd => a,
        .copysign, .fmin, .fclip => if (std.math.isNan(a) or std.math.isNan(b)) std.math.nan(f128) else switch (c.op) {
            .copysign => if (std.math.signbit(b)) -@abs(a) else @abs(a),
            .fmin => if (a < b or (a == b and std.math.signbit(a))) a else b,
            .fclip => if (std.math.signbit(a)) -@min(@abs(a), @abs(b)) else @min(@abs(a), @abs(b)),
            else => unreachable,
        },
        else => unreachable,
    };
    store(cpu, c.dst, value, single or c.op == .rnd, false);
}

pub fn scale(x: f128, n: i32) f128 {
    return std.math.ldexp(x, std.math.clamp(n, -512, 512));
}

pub fn integer(cpu: *const Cpu, x: f128, truncate: bool) u32 {
    const m = mode(cpu);
    if (std.math.isNan(x)) return 0xffffffff;
    var v = if (truncate) @trunc(x) else @floor(x);
    if (!truncate and m & 0x8000 == 0 and @abs(x) < 0x1p32) {
        const tail = x - v;
        if (tail > 0.5 or (tail == 0.5 and @as(i64, @intFromFloat(v)) & 1 != 0)) v += 1;
    }
    if (v >= -0x1p31 and v < 0x1p31) return @bitCast(@as(i32, @intFromFloat(v)));
    if (m & 0x2000 == 0) return 0xffffffff;
    return if (v < 0) 0x80000000 else 0x7fffffff;
}

pub fn seed(cpu: *const Cpu, x: u32, root: bool) u32 {
    const input: f32 = @bitCast(x);
    if ((if (root) cpu.rsqrts else cpu.recips) == .native)
        return @bitCast(1.0 / (if (root) @sqrt(input) else input));
    const sign = x & 0x80000000;
    const e: i32 = @intCast((x >> 23) & 255);
    if (e == 0) return sign | 0x7f800000;
    if ((root and sign != 0) or std.math.isNan(input)) return 0xffffffff;
    if (e == 255 or (!root and e > 252)) return sign;
    const mantissa = if (root) blk: {
        const index = (x >> 17) & 63;
        const divisor = (64 + index) << @intFromBool(e & 1 == 0);
        break :blk @as(u32, @intFromFloat(@sqrt(4194304.0 / @as(f64, @floatFromInt(divisor)))));
    } else 32768 / (128 + ((x >> 16) & 127));
    const exponent: u32 = @intCast(if (root) 126 - ((e - 127) >> 1) else 253 - e);
    return sign | (exponent << 23) | (if (mantissa == 256) @as(u32, 0x7f8000) else (mantissa - 128) << 16);
}

test "extended rounding, cancellation, exceptional values and integer conversion" {
    const equal = std.testing.expectEqual;
    try equal(0x3f80000000, pack(1 + 0x1p-32, false, false));
    try equal(0x3f80000002, pack(1 + 3 * 0x1p-32, false, false));
    try equal(0xbf80000001, pack(-1 - 3 * 0x1p-32, false, true));
    try equal(0x3f7fffffff, pack(add(1, -0x1p-126), false, true));
    try equal(0x7f7fffff00, pack(0x1p128, true, true));
    try equal(0x7f80000000, pack(0x1p128, false, false));
    try equal(0x8000000000, pack(-0x1p-127, false, false));
    try equal(0xffffffffff, pack(std.math.nan(f128), false, false));
    var cpu: Cpu = .{ .mode1_precision = true };
    try equal(2, integer(&cpu, 2.5, false));
    try equal(0xfffffffc, integer(&cpu, -3.5, false));
    cpu.mode1 = 0x8000;
    try equal(0xfffffffe, integer(&cpu, -1.25, false));
    try equal(0xffffffff, integer(&cpu, -1.25, true));
}

test "independent reciprocal and reciprocal square root seed selection" {
    var cpu: Cpu = .{};
    inline for (.{ false, true }) |root| {
        try std.testing.expectEqual(0x3f800000, seed(&cpu, 0x3f800000, root));
        if (root) cpu.rsqrts = .candidate else cpu.recips = .candidate;
        try std.testing.expectEqual(0x3f7f8000, seed(&cpu, 0x3f800000, root));
        try std.testing.expectEqual(0x3f800000, seed(&cpu, 0x3f800000, !root));
        try std.testing.expectEqual(0xff800000, seed(&cpu, 0x80000000, root));
        try std.testing.expectEqual(0, seed(&cpu, 0x7f800000, root));
        var hash: u32 = 2166136261;
        for (0..128) |index| {
            const i: u32 = @intCast(index);
            const input = if (root) 0x3f000000 | (i << 17) else 0x3f800000 | (i << 16);
            const value = seed(&cpu, input, root);
            hash = (hash ^ ((value & 0x7fffff) >> 15)) *% 16777619;
        }
        try std.testing.expectEqual(if (root) 0xc4993514 else 0x7a0b9adc, hash);
        cpu = .{};
    }
}
