const CodeGen = @import("CodeGen.zig");
const Air = @import("../../Air.zig");
const Type = @import("../../Type.zig");
const Instruction = @import("instruction.zig").Instruction;
const Compute = @FieldType(@FieldType(Instruction, "compute"), "operation");
const Shift = @FieldType(@FieldType(Instruction, "shift_immediate"), "shift");
const Error = CodeGen.Error;
const Index = Air.Inst.Index;
const Tag = Air.Inst.Tag;

fn imm(cg: *CodeGen, dst: u4, value: u32) Error!void {
    try cg.emit(.{ .immediate = .{ .reg = dst, .value = value } });
}

fn one(cg: *CodeGen, op: @FieldType(@FieldType(Compute, "unary"), "op"), dst: u4, x: u4) Error!void {
    try cg.emit(.{ .compute = .{ .operation = .{ .unary = .{ .op = op, .dst = dst, .x = x } } } });
}

fn two(cg: *CodeGen, op: @FieldType(@FieldType(Compute, "binary"), "op"), dst: u4, x: u4, y: u4) Error!void {
    try cg.emit(.{ .compute = .{ .operation = .{ .binary = .{ .op = op, .dst = dst, .x = x, .y = y } } } });
}

fn extended(cg: *CodeGen, op: @FieldType(@FieldType(Compute, "extended"), "op"), dst: u4, x: u4, y: u4) Error!void {
    try cg.emit(.{ .compute = .{ .operation = .{ .extended = .{ .op = op, .dst = dst, .x = x, .y = y } } } });
}

pub fn immediateShift(cg: *CodeGen, op: @FieldType(Shift, "op"), dst: u4, src: u4, control: u12) Error!void {
    try cg.emit(.{ .shift_immediate = .{ .shift = .{ .op = op, .dst = dst, .x = src, .immediate = control } } });
}

pub fn constantBitOp(cg: *CodeGen, inst: Index, tag: Tag) Error!bool {
    const bin = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const swap = bin.lhs.toInterned() != null;
    const index = (if (swap) bin.lhs else bin.rhs).toInterned() orelse return false;
    if (cg.zcu.intern_pool.indexToKey(index) != .int) return false;
    const value = @import("../../Value.zig").fromInterned(index);
    const mask: u32 = @truncate(@as(u64, @bitCast(value.toSignedInt(cg.zcu))));
    const bit = if (tag == .bit_and) ~mask else mask;
    const op: @FieldType(Shift, "op") = if (@popCount(bit) == 1) switch (tag) {
        .bit_and => .bclr,
        .bit_or => .bset,
        .xor => .btgl,
        else => unreachable,
    } else if (tag == .bit_and and mask != 0 and mask != 0xffffffff and mask & (mask +% 1) == 0) .fext else return false;
    const ref = if (swap) bin.rhs else bin.lhs;
    const src = try cg.operand(ref);
    if (cg.live.operandDies(inst, @intFromBool(swap)) or ref.toInterned() != null) cg.regs[src] = null;
    const dst = try cg.allocate(inst.toRef());
    try immediateShift(cg, op, dst, src, if (op == .fext) @as(u12, @popCount(mask)) << 6 else @ctz(bit));
    return true;
}

fn negateIfNegative(cg: *CodeGen, reg: u4) Error!void {
    try cg.emit(.{ .compute = .{ .condition = .lt, .operation = .{ .unary = .{ .op = .neg, .dst = reg, .x = reg } } } });
}

fn magnitude(cg: *CodeGen, dst: u4, src: u4) Error!void {
    try extended(cg, .abs, dst, src, 0);
}

fn intWidth(cg: *CodeGen, ty: Type) Error!u6 {
    if (!ty.isInt(cg.zcu)) return cg.fail("SHARC requires an integer operand", .{});
    const bits = ty.intInfo(cg.zcu).bits;
    if (bits == 0 or bits > 32) return cg.fail("SHARC integer casts require 1 to 32 bits", .{});
    return @intCast(bits);
}

pub fn unary(cg: *CodeGen, inst: Index, tag: Tag) Error!void {
    const data = cg.air.instructions.items(.data)[@backingInt(inst)];
    const ref = if (tag == .neg) data.un_op else data.ty_op.operand;
    const input = cg.air.typeOf(ref, &cg.zcu.intern_pool);
    const output = cg.air.typeOfIndex(inst, &cg.zcu.intern_pool);
    if (cg.live.isUnused(inst)) return;
    const src = try cg.operand(ref);
    if (tag == .trunc or tag == .int_cast) {
        _ = try intWidth(cg, input);
        const bits = try intWidth(cg, output);
        const dies = cg.live.operandDies(inst, 0) or ref.toInterned() != null;
        if (bits == 32 and dies) {
            cg.regs[src] = inst.toRef();
            return;
        }
        if (dies) cg.regs[src] = null;
        const dst = try cg.allocate(inst.toRef());
        if (bits == 32) return cg.move(dst, src);
        return immediateShift(cg, if (output.isSignedInt(cg.zcu)) .fext_signed else .fext, dst, src, @as(u12, bits) << 6);
    }
    const dst = try cg.allocate(inst.toRef());
    const saved = cg.regs;
    defer {
        cg.regs = saved;
        if (cg.live.operandDies(inst, 0) or ref.toInterned() != null) cg.regs[src] = null;
    }
    switch (tag) {
        .not => {
            try cg.checkType(ref);
            try one(cg, .bit_not, dst, src);
        },
        .abs => switch (input.toIntern()) {
            .f32_type => try one(cg, .fabs, dst, src),
            .i32_type => try magnitude(cg, dst, src),
            .u32_type, .usize_type => try cg.move(dst, src),
            else => return cg.fail("unsupported SHARC absolute value", .{}),
        },
        .neg => {
            if (input.toIntern() != .f32_type) return cg.fail("SHARC floating negation requires f32", .{});
            try immediateShift(cg, .btgl, dst, src, 31);
        },
        .float_from_int => {
            if (output.toIntern() != .f32_type) return cg.fail("SHARC float conversion requires f32", .{});
            try cg.checkType(ref);
            if (input.isSignedInt(cg.zcu)) return one(cg, .float, dst, src);
            const high = try cg.allocate(.none);
            const scale = try cg.allocate(.none);
            try immediateShift(cg, .fext, dst, src, 16 << 6);
            try one(cg, .float, dst, dst);
            try immediateShift(cg, .lshift, high, src, 0xf0);
            try one(cg, .float, high, high);
            try imm(cg, scale, @bitCast(@as(f32, 65536)));
            try two(cg, .fmul, high, high, scale);
            try two(cg, .fadd, dst, dst, high);
        },
        .int_from_float => {
            if (input.toIntern() != .f32_type) return cg.fail("SHARC integer conversion requires f32", .{});
            try cg.checkType(inst.toRef());
            if (output.isSignedInt(cg.zcu)) return one(cg, .trunc, dst, src);
            const bias = try cg.allocate(.none);
            try imm(cg, bias, @bitCast(@as(f32, 2147483648)));
            try cg.emit(.{ .compute = .{ .operation = .{ .compare = .{ .float = true, .x = src, .y = bias } } } });
            const low = try cg.jump(.lt);
            try two(cg, .fsub, dst, src, bias);
            try one(cg, .trunc, dst, dst);
            try immediateShift(cg, .bset, dst, dst, 31);
            const end = try cg.jump(.always);
            try cg.patchJump(low, cg.mir.instructions.items.len);
            try one(cg, .trunc, dst, src);
            try cg.patchJump(end, cg.mir.instructions.items.len);
        },
        else => unreachable,
    }
}

pub fn binary(cg: *CodeGen, inst: Index, tag: Tag) Error!void {
    const bin = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    if (tag == .div_float_optimized) {
        if (cg.air.typeOfIndex(inst, &cg.zcu.intern_pool).toIntern() != .f32_type)
            return cg.fail("SHARC floating division requires f32", .{});
    } else try cg.checkType(bin.lhs);
    if (cg.live.isUnused(inst)) return;
    const signed = tag != .div_float_optimized and cg.air.typeOf(bin.lhs, &cg.zcu.intern_pool).isSignedInt(cg.zcu);
    const x = try cg.operand(bin.lhs);
    if (tag == .shl or tag == .shr) {
        if (bin.rhs.toInterned()) |idx| {
            const value = @import("../../Value.zig").fromInterned(idx);
            if (value.isUndef(cg.zcu)) return cg.fail("undefined SHARC operand", .{});
            const amount: u8 = @intCast(value.toSignedInt(cg.zcu));
            if (cg.live.operandDies(inst, 0) or bin.lhs.toInterned() != null) cg.regs[x] = null;
            const dst = try cg.allocate(inst.toRef());
            const control: u8 = if (tag == .shr) 0 -% amount else amount;
            return immediateShift(cg, if (tag == .shr and signed) .ashift else .lshift, dst, x, control);
        }
    }
    const y = try cg.operand(bin.rhs);
    const dst = try cg.allocate(inst.toRef());
    const saved = cg.regs;
    defer {
        cg.regs = saved;
        if (cg.live.operandDies(inst, 0) or bin.lhs.toInterned() != null) cg.regs[x] = null;
        if (cg.live.operandDies(inst, 1) or bin.rhs.toInterned() != null) cg.regs[y] = null;
    }
    switch (tag) {
        .div_float_optimized => try floatDivide(cg, x, y, dst),
        .shl => try two(cg, .lshift, dst, x, y),
        .shr => {
            try one(cg, .neg, dst, y);
            if (signed) return extended(cg, .ashift, dst, x, dst);
            try two(cg, .lshift, dst, x, dst);
        },
        .div_trunc, .rem => {
            var skip: u5 = 0;
            if (!signed) {
                if (bin.lhs.toInterned()) |idx| {
                    const value: u32 = @intCast(@import("../../Value.zig").fromInterned(idx).toSignedInt(cg.zcu));
                    skip = @intCast(@min(31, @clz(value)));
                }
            }
            try divide(cg, x, y, dst, signed, tag == .rem, skip);
        },
        else => unreachable,
    }
}

fn freeInBank(cg: *CodeGen, first: u4) ?u4 {
    for (0..4) |i| {
        const reg = first + @as(u4, @intCast(i));
        if (cg.regs[reg] == null) return reg;
    }
    return null;
}

fn floatDivide(cg: *CodeGen, x: u4, y: u4, dst: u4) Error!void {
    const numerator = freeInBank(cg, 4);
    const constant = freeInBank(cg, 8);
    const denominator = freeInBank(cg, 12);
    const parallel = dst < 4 and numerator != null and constant != null and denominator != null;
    const n = if (parallel) numerator.? else try cg.allocate(.none);
    const two_reg = if (parallel) constant.? else try cg.allocate(.none);
    const d = if (parallel) denominator.? else try cg.allocate(.none);
    try imm(cg, two_reg, @bitCast(@as(f32, 2)));
    try cg.emit(.{ .compute = .{ .operation = .{ .extended = .{ .op = .recips, .dst = dst, .x = y, .y = 0 } } } });
    var dividend = x;
    if (parallel and x / 4 != 1) {
        try cg.move(n, x);
        dividend = n;
    }
    for (0..3) |i| {
        try two(cg, .fmul, d, dst, if (i == 0) y else d);
        if (parallel) {
            try cg.emit(.{ .compute = .{ .operation = .{ .extended = .{
                .op = .mul_sub,
                .secondary = n,
                .dst = dst,
                .x = (dst << 2) | (dividend & 3),
                .y = ((two_reg & 3) << 2) | (d & 3),
            } } } });
        } else {
            try two(cg, .fmul, n, dst, dividend);
            try two(cg, .fsub, dst, two_reg, d);
        }
        dividend = n;
    }
    try two(cg, .fmul, dst, dst, n);
}

fn divide(cg: *CodeGen, x: u4, y: u4, dst: u4, signed: bool, remainder: bool, skip: u5) Error!void {
    const q = if (remainder) try cg.allocate(.none) else dst;
    const r = if (remainder) dst else try cg.allocate(.none);
    const d = if (signed) try cg.allocate(.none) else y;
    const candidate = try cg.allocate(.none);
    if (signed) {
        try magnitude(cg, q, x);
        try magnitude(cg, d, y);
    } else if (skip != 0) {
        try immediateShift(cg, .lshift, q, x, skip);
    } else {
        try cg.move(q, x);
    }
    try imm(cg, r, 0);
    const site = cg.mir.instructions.items.len;
    try cg.emit(.{ .counted_loop = .{ .count = 32 - @as(u16, skip), .offset = 0 } });
    try two(cg, .add, q, q, q);
    try extended(cg, .add_carry, r, r, r);
    try two(cg, .sub, candidate, r, d);
    try cg.emit(.{ .move = .{ .condition = .ac, .dst = r, .src = candidate, .compute = .{ .unary = .{ .op = .inc, .dst = q, .x = q } } } });
    cg.mir.instructions.items[site].counted_loop.offset = @intCast(cg.mir.instructions.items.len - site - 1);
    if (signed) {
        if (remainder) try one(cg, .pass, candidate, x) else try two(cg, .bit_xor, candidate, x, y);
        try negateIfNegative(cg, dst);
    }
}
