const std = @import("std");
const Cpu = @import("cpu.zig").Cpu;
const fp = @import("floating.zig");

fn flags(cpu: *Cpu, a: u32, b: u32, sub: bool) void {
    const r = if (sub) a -% b else a +% b;
    const overflow = (a ^ r) & (if (sub) a ^ b else ~(a ^ b));
    cpu.astat_other &= ~@as(u32, 10);
    if (overflow >> 31 != 0) cpu.astat_other |= 2;
    if (if (sub) a >= b else r < a) cpu.astat_other |= 8;
}

fn fix(cpu: *Cpu, x: f128) u32 {
    if (cpu.mode1_precision) return fp.integer(cpu, x, false);
    const v = if (cpu.mode1 & 0x8000 != 0) @floor(x) else @round(x);
    if (!(v >= -2147483648.0 and v < 2147483648.0)) return 0x80000000;
    return @bitCast(@as(i32, @intFromFloat(v)));
}

const multiplier = @import("multiplier.zig");
const shifter = @import("shifter.zig");
const isa = @import("../isa/instruction.zig");

fn fixed(cpu: *Cpu, c: isa.ExtendedCompute) void {
    const parallel = c.op == .mul_ssfr_add;
    const x = cpu.regs[if (parallel) 8 + (c.y >> 2) else c.x];
    const y = switch (c.op) {
        .mul_ssfr_add => cpu.regs[12 + (c.y & 3)],
        .inc_carry, .dec_borrow, .abs => 0,
        else => cpu.regs[c.y],
    };
    const a: i64 = signed(x);
    const b: i64 = signed(y);
    const carry: i64 = @intFromBool(cpu.astat_other & 8 != 0);
    cpu.astat_other &= ~@as(u32, 0x43a);
    var ac = false;
    const result: i64 = switch (c.op) {
        .add_carry, .inc_carry, .mul_ssfr_add => blk: {
            const ci = if (parallel) 0 else carry;
            ac = @as(i64, x) + y + ci > 0xffffffff;
            break :blk a + b + ci;
        },
        .sub_borrow, .dec_borrow => blk: {
            ac = @as(i64, x) >= @as(i64, y) + 1 - carry;
            break :blk a - b + carry - 1;
        },
        .avg => blk: {
            ac = x +% y < x;
            const sum = a + b;
            if (fp.mode(cpu) & 0x8000 != 0) break :blk @divTrunc(sum, 2);
            break :blk (sum >> 1) + @as(i64, @intFromBool(sum & 3 == 3));
        },
        .abs => blk: {
            if (a < 0) cpu.astat_other |= 16;
            ac = a == 0;
            break :blk @intCast(@abs(a));
        },
        .min => @min(a, b),
        .max => @max(a, b),
        else => unreachable,
    };
    if (parallel) multiplier.fixed(cpu, c);
    if (ac) cpu.astat_other |= 8;
    const saturated = std.math.clamp(result, -2147483648, 2147483647);
    if (saturated != result) {
        cpu.astat_other |= 2;
        cpu.stky |= 4;
    }
    const value: i32 = @truncate(if (cpu.mode1 & 0x2000 != 0) saturated else result);
    cpu.regs[c.dst] = @bitCast(value);
    cpu.reg_low[c.dst] = 0;
    cpu.zero = value == 0;
    cpu.negative = value < 0;
}

fn execute(cpu: *Cpu, c: isa.ExtendedCompute) !void {
    const op = c.op;
    const dst = &cpu.regs[c.dst];
    const x = cpu.regs[c.x];
    const y = cpu.regs[c.y];
    const floating = switch (op) {
        .favg, .scalb, .recips, .rsqrts, .float_scaled, .fmax, .mul_add, .mul_sub => true,
        else => false,
    };
    const value: u32 = switch (op) {
        .add_carry, .inc_carry, .sub_borrow, .dec_borrow, .avg, .abs, .min, .max, .mul_ssfr_add => return fixed(cpu, c),
        .mul_uuf, .mul_sui, .mul_usf, .mul_ssf, .mul_ssfr => return multiplier.fixed(cpu, c),
        .mul_mr_uuf, .mac_mr_uuf, .mac_ssi, .mac_mr_ssi => return multiplier.accumulator(cpu, c),
        .fneg, .rnd, .copysign, .fmin, .fclip, .fadd_sub, .mul_add_sub => return fp.alu(cpu, c),
        .clip => @bitCast(@as(i32, @intCast(std.math.clamp(@as(i64, signed(x)), -@as(i64, @abs(signed(y))), @as(i64, @abs(signed(y))))))),
        .mant => switch (x >> 23 & 255) {
            0 => 0,
            255 => 0xffffffff,
            else => x << 8 | 0x80000000 | @as(u32, if (fp.mode(cpu) & 0x10000 == 0) cpu.reg_low[c.x] else 0),
        },
        .add_sub => {
            const difference = x -% y;
            const sum = x +% y;
            cpu.regs[c.secondary] = difference;
            cpu.reg_low[c.secondary] = 0;
            dst.* = sum;
            cpu.reg_low[c.dst] = 0;
            flags(cpu, x, y, true);
            const subtract_flags = cpu.astat_other & 10;
            flags(cpu, x, y, false);
            cpu.astat_other |= subtract_flags;
            cpu.zero = sum == 0 or difference == 0;
            cpu.negative = signed(sum | difference) < 0;
            return;
        },
        .favg => if (cpu.mode1_precision) fp.result(cpu, c.dst, fp.add(fp.read(cpu, c.x), fp.read(cpu, c.y)) * 0.5, false) else @bitCast((float(x) + float(y)) * 0.5),
        .scalb => if (cpu.mode1_precision) fp.result(cpu, c.dst, fp.scale(fp.read(cpu, c.x), signed(y)), false) else @bitCast(std.math.ldexp(float(x), signed(y))),
        .logb => @bitCast(@as(i32, @intCast(x >> 23 & 255)) - 127),
        .recips, .rsqrts => fp.seed(cpu, x, op == .rsqrts),
        .fix_scaled => fix(cpu, if (cpu.mode1_precision) fp.scale(fp.read(cpu, c.x), signed(y)) else std.math.ldexp(float(x), signed(y))),
        .float_scaled => if (cpu.mode1_precision) fp.result(cpu, c.dst, fp.scale(@floatFromInt(signed(x)), signed(y)), true) else @bitCast(std.math.ldexp(@as(f32, @floatFromInt(signed(x))), signed(y))),
        .fmax => if (cpu.mode1_precision) fp.result(cpu, c.dst, @max(fp.read(cpu, c.x), fp.read(cpu, c.y)), false) else @bitCast(@max(float(x), float(y))),
        .ashift, .or_shift, .fext, .exp, .leftz, .lefto, .bset, .bclr, .btgl, .btst => return shifter.register(cpu, c),
        .clear_mr, .mul_mr, .sub_product, .read_mr, .write_mr => return multiplier.accumulator(cpu, c),
        .mul_add, .mul_sub => blk: {
            if (cpu.mode1_precision) {
                const lhs = fp.read(cpu, 8 + (c.y >> 2));
                const rhs = fp.read(cpu, 12 + (c.y & 3));
                const product = fp.read(cpu, c.x >> 2) * fp.read(cpu, 4 + (c.x & 3));
                cpu.regs[c.secondary] = fp.result(cpu, c.secondary, product, false);
                multiplier.setNegative(cpu, cpu.regs[c.secondary] >> 31 != 0);
                break :blk fp.result(cpu, c.dst, fp.add(lhs, if (op == .mul_add) rhs else -rhs), false);
            }
            const a = float(cpu.regs[8 + (c.y >> 2)]);
            const b = float(cpu.regs[12 + (c.y & 3)]);
            cpu.regs[c.secondary] = @bitCast(float(cpu.regs[c.x >> 2]) * float(cpu.regs[4 + (c.x & 3)]));
            break :blk @bitCast(if (op == .mul_add) a + b else a - b);
        },
    };
    dst.* = value;
    if (!floating or op == .recips or op == .rsqrts or !cpu.mode1_precision) cpu.reg_low[c.dst] = 0;
    cpu.zero = if (floating) float(value) == 0 else value == 0;
    cpu.negative = if (floating) float(value) < 0 else op != .mant and signed(value) < 0;
}

pub fn compute(self: *Cpu, operation: isa.Compute) !void {
    var dst: u4 = undefined;
    var floating = false;
    var set_flags = true;
    const value: u32 = switch (operation) {
        .none => return,
        .extended => |code| return execute(self, code),
        .compare => |c| {
            self.astat_other &= ~@as(u32, 10);
            const a = self.regs[c.x];
            const b = self.regs[c.y];
            if (c.float and self.mode1_precision) {
                const lhs = fp.read(self, c.x);
                const rhs = fp.read(self, c.y);
                self.zero = lhs == rhs;
                self.negative = lhs < rhs;
            } else if (c.float) {
                self.zero = float(a) == float(b);
                self.negative = float(a) < float(b);
            } else {
                self.zero = a == b;
                self.negative = signed(a) < signed(b);
            }
            return;
        },
        .binary => |b| blk: {
            dst = b.dst;
            const x = self.regs[b.x];
            const y = self.regs[b.y];
            if (b.op == .add or b.op == .sub) flags(self, x, y, b.op == .sub) else if (b.op != .lshift and b.op != .fmul and b.op != .mul_ssi and b.op != .mul_uui) self.astat_other &= ~@as(u32, 10);
            floating = b.op == .fadd or b.op == .fsub or b.op == .fmul;
            set_flags = switch (b.op) {
                .fmul, .mul_ssi, .mul_uui, .lshift => false,
                else => true,
            };
            if (floating and self.mode1_precision) {
                const lhs = fp.read(self, b.x);
                const rhs = fp.read(self, b.y);
                break :blk fp.result(self, dst, if (b.op == .fmul) lhs * rhs else fp.add(lhs, if (b.op == .fsub) -rhs else rhs), false);
            }
            break :blk switch (b.op) {
                .add => x +% y,
                .sub => x -% y,
                .bit_and => x & y,
                .bit_or => x | y,
                .bit_xor => x ^ y,
                .mul_ssi, .mul_uui => x *% y,
                .fadd => @bitCast(float(x) + float(y)),
                .fsub => @bitCast(float(x) - float(y)),
                .fmul => @bitCast(float(x) * float(y)),
                .lshift => {
                    const shifted = shifter.shift(x, signed(y), false);
                    shifter.status(self, shifted, signed(y) > 0, false);
                    break :blk shifted;
                },
            };
        },
        .unary => |u| blk: {
            dst = u.dst;
            const x = self.regs[u.x];
            switch (u.op) {
                .inc, .dec => flags(self, x, 1, u.op == .dec),
                .neg => flags(self, 0, x, true),
                else => self.astat_other &= ~@as(u32, 10),
            }
            floating = u.op == .float or u.op == .fabs or u.op == .fpass;
            if (self.mode1_precision) switch (u.op) {
                .float => break :blk fp.result(self, dst, @floatFromInt(signed(x)), true),
                .fabs, .fpass => {
                    const input = fp.read(self, u.x);
                    break :blk fp.result(self, dst, if (u.op == .fabs) @abs(input) else input, false);
                },
                .fix => break :blk fix(self, fp.read(self, u.x)),
                .trunc => break :blk fp.integer(self, fp.read(self, u.x), true),
                else => {},
            };
            break :blk switch (u.op) {
                .pass, .fpass => x,
                .inc => x +% 1,
                .dec => x -% 1,
                .neg => 0 -% x,
                .bit_not => ~x,
                .fabs => x & 0x7fff_ffff,
                .float => @bitCast(@as(f32, @floatFromInt(signed(x)))),
                .trunc => if (float(x) >= -2147483648.0 and float(x) < 2147483648.0)
                    @bitCast(@as(i32, @intFromFloat(float(x))))
                else
                    return error.FloatRange,
                .fix => fix(self, float(x)),
            };
        },
    };
    self.regs[dst] = value;
    if (!floating or !self.mode1_precision) self.reg_low[dst] = 0;
    if (operation == .binary) switch (operation.binary.op) {
        .mul_ssi, .mul_uui, .fmul => {
            multiplier.setNegative(self, value >> 31 != 0);
        },
        else => {},
    };
    if (set_flags) {
        self.zero = if (floating) float(value) == 0 else value == 0;
        self.negative = if (floating) float(value) < 0 else signed(value) < 0;
    }
}

fn float(value: u32) f32 {
    return @bitCast(value);
}

fn signed(value: u32) i32 {
    return @bitCast(value);
}
