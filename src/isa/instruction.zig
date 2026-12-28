const std = @import("std");

pub const Condition = enum(u5) {
    eq,
    lt,
    le,
    ac,
    av,
    mv,
    ms,
    sv,
    sz,
    flag0,
    flag1,
    flag2,
    flag3,
    tf,
    bm,
    not_lce,
    ne,
    ge,
    gt,
    not_ac,
    not_av,
    not_mv,
    not_ms,
    not_sv,
    not_sz,
    not_flag0,
    not_flag1,
    not_flag2,
    not_flag3,
    not_tf,
    not_bm,
    always,
};

pub const ExtendedCompute = struct {
    op: enum(u11) {
        add_carry = 0x05,
        sub_borrow = 0x06,
        avg = 0x09,
        inc_carry = 0x25,
        dec_borrow = 0x26,
        abs = 0x30,
        min = 0x61,
        max = 0x62,
        clip = 0x63,
        add_sub = 0x70,
        favg = 0x89,
        fneg = 0xa2,
        rnd = 0xa5,
        mant = 0xad,
        scalb = 0xbd,
        logb = 0xc1,
        recips = 0xc4,
        rsqrts = 0xc5,
        fix_scaled = 0xd9,
        float_scaled = 0xda,
        copysign = 0xe0,
        fmin = 0xe1,
        fmax = 0xe2,
        fclip = 0xe3,
        fadd_sub = 0xf0,
        clear_mr = 0x114,
        mul_mr = 0x144,
        mul_uuf = 0x148,
        mul_mr_uuf = 0x14c,
        mul_sui = 0x150,
        mul_usf = 0x168,
        mul_ssf = 0x178,
        mul_ssfr = 0x179,
        mac_mr_uuf = 0x18c,
        mac_ssi = 0x1b0,
        mac_mr_ssi = 0x1b4,
        sub_product = 0x1c0,
        ashift = 0x204,
        or_shift = 0x220,
        fext = 0x240,
        exp = 0x280,
        leftz = 0x288,
        lefto = 0x28c,
        bset = 0x2c0,
        bclr = 0x2c4,
        btgl = 0x2c8,
        btst = 0x2cc,
        read_mr = 0x400,
        write_mr = 0x410,
        mul_ssfr_add = 0x440,
        mul_add = 0x580,
        mul_sub = 0x590,
        mul_add_sub = 0x700,
    },
    dst: u4,
    x: u4,
    y: u4,
    secondary: u4 = 0,
    difference: u4 = 0,

    fn decode(op: u11, dst: u4, x: u4, y: u4) !ExtendedCompute {
        if ((op == 0x280 or op == 0x28c) and y != 0 or op == 0x2cc and dst != 0) return error.UnsupportedCompute;
        switch (op) {
            0x25, 0x26, 0x30, 0xa2, 0xa5 => if (y != 0) return error.UnsupportedCompute,
            0x14c, 0x18c, 0x1b4 => if (dst != 0) return error.UnsupportedCompute,
            0x700...0x7ff => return .{ .op = .mul_add_sub, .dst = dst, .x = x, .y = y, .secondary = @truncate(op), .difference = @truncate(op >> 4) },
            else => {},
        }
        const base: u11 = switch (op) {
            0x70...0x7f, 0xf0...0xff, 0x440...0x44f, 0x580...0x59f, 0x400...0x402, 0x404...0x406, 0x410...0x412, 0x414...0x416 => op & 0x7f0,
            else => op,
        };
        return .{ .op = std.enums.fromInt(@FieldType(ExtendedCompute, "op"), base) orelse return error.UnsupportedCompute, .dst = dst, .x = x, .y = y, .secondary = @intCast(op - base) };
    }
};

pub const Compute = union(enum) {
    none,
    extended: ExtendedCompute,
    binary: struct {
        op: enum(u11) {
            add = 0x01,
            sub = 0x02,
            bit_and = 0x40,
            bit_or = 0x41,
            bit_xor = 0x42,
            fadd = 0x81,
            fsub = 0x82,
            fmul = 0x130,
            mul_uui = 0x140,
            mul_ssi = 0x170,
            lshift = 0x200,
        },
        dst: u4,
        x: u4,
        y: u4,
    },
    unary: struct {
        op: enum(u11) {
            pass = 0x21,
            neg = 0x22,
            inc = 0x29,
            dec = 0x2a,
            bit_not = 0x43,
            fpass = 0xa1,
            fabs = 0xb0,
            fix = 0xc9,
            float = 0xca,
            trunc = 0xcd,
        },
        dst: u4,
        x: u4,
    },
    compare: struct { float: bool = false, x: u4, y: u4 },

    pub fn decode(code: u23) !Compute {
        if (code == 0) return .none;
        const op: u11 = @truncate(code >> 12);
        const dst: u4 = @truncate(code >> 8);
        const x: u4 = @truncate(code >> 4);
        const y: u4 = @truncate(code);
        if (op == 10 or op == 138) return .{ .compare = .{ .float = op == 138, .x = x, .y = y } };
        if (std.enums.fromInt(@FieldType(@FieldType(Compute, "binary"), "op"), op)) |tag|
            return .{ .binary = .{ .op = tag, .dst = dst, .x = x, .y = y } };
        if (std.enums.fromInt(@FieldType(@FieldType(Compute, "unary"), "op"), op)) |tag|
            return .{ .unary = .{ .op = tag, .dst = dst, .x = x } };
        return .{ .extended = try ExtendedCompute.decode(op, dst, x, y) };
    }

    fn encode(self: Compute) u23 {
        return switch (self) {
            .none => 0,
            .extended => |e| field(@backingInt(e.op) | e.secondary | (@as(u11, e.difference) << 4), e.dst, e.x, e.y),
            .binary => |b| field(@backingInt(b.op), b.dst, b.x, b.y),
            .unary => |u| field(@backingInt(u.op), u.dst, u.x, 0),
            .compare => |c| field(if (c.float) 0x8a else 0x0a, 0, c.x, c.y),
        };
    }

    fn field(op: u11, dst: u4, x: u4, y: u4) u23 {
        return @as(u23, op) << 12 | @as(u23, dst) << 8 | @as(u23, x) << 4 | y;
    }
};

const Space = enum(u1) { dm, pm };
const Direction = enum(u1) { load, store };
const Target = union(enum) { absolute: u24, relative: i24 };
pub const Transfer = struct { index: u3, modifier: u3, reg: u4, direction: Direction };
pub const Shift = struct {
    op: enum(u6) { lshift = 0, ashift = 1, rot = 2, or_lshift = 8, or_ashift = 9, fext = 16, fdep = 17, fext_signed = 18, fdep_signed = 19, or_fdep = 25, or_fdep_signed = 27, bset = 48, bclr = 49, btgl = 50, btst = 51 },
    dst: u4,
    x: u4,
    immediate: u12,

    fn decode(w: u48) !Shift {
        return .{ .op = std.enums.fromInt(@FieldType(Shift, "op"), @as(u6, @truncate(w >> 16))) orelse return error.UnsupportedShift, .dst = @truncate(w >> 4), .x = @truncate(w), .immediate = @intCast((w >> 8 & 255) | (w >> 19 & 0xf00)) };
    }
    fn encode(s: Shift) u48 {
        return @as(u48, @backingInt(s.op)) << 16 | @as(u48, s.immediate & 255) << 8 | @as(u48, s.immediate >> 8) << 27 | @as(u48, s.dst) << 4 | s.x;
    }
};
pub const ComputeBranch = struct {
    target: union(enum) { indirect: struct { index: u3, modifier: u3 }, relative: i6, rts, rti },
    call: bool = false,
    loop_abort: bool = false,
    loop_reentry: bool = false,
    else_dm: ?Transfer = null,
    delayed: bool = false,
    condition: Condition = .always,
    otherwise: bool = false,
    compute: Compute = .none,

    fn encode(b: ComputeBranch) u48 {
        const target: u48 = switch (b.target) {
            .indirect => |t| Instruction.bits(t.index, 30) | Instruction.bits(t.modifier, 27),
            .relative => |o| Instruction.bits(@as(u6, @bitCast(o)), 27),
            .rts, .rti => 0,
        };
        const common = Instruction.flow(b.condition, b.delayed) | target | b.compute.encode();
        if (b.else_dm) |dm| {
            std.debug.assert(b.condition != .always and b.otherwise and !b.call and !b.delayed and !b.loop_abort and !b.loop_reentry);
            std.debug.assert(b.target == .relative or b.target == .indirect);
            return common | 0xc00000000000 | Instruction.bits(@intFromBool(b.target == .relative), 45) |
                Instruction.bits(@backingInt(dm.direction), 44) | Instruction.bits(dm.index, 41) |
                Instruction.bits(dm.modifier, 38) | Instruction.bits(dm.reg, 23);
        }
        std.debug.assert(!b.loop_reentry or b.target == .rts);
        const opcode: u48 = switch (b.target) {
            .indirect => 8,
            .relative => 9,
            .rts => 10,
            .rti => 11,
        };
        return common | (opcode << 40) | Instruction.bits(@intFromBool(b.call), 39) |
            Instruction.bits(@intFromBool(b.loop_abort), 38) | Instruction.bits(@intFromBool(b.otherwise), 25) |
            Instruction.bits(@intFromBool(b.loop_reentry), 24);
    }
};

pub const Instruction = union(enum) {
    bit_test: struct { reg: u4, mask: u32 },
    bit_reverse: u3,
    shift_immediate: struct { condition: Condition = .always, shift: Shift },
    compute_modify: struct { condition: Condition = .always, space: Space, index: u3, modifier: u3, compute: Compute = .none },
    branch_compute: ComputeBranch,
    conditional_loop: struct { condition: Condition, offset: i24 },
    stack_op: u8,
    dual_transfer: struct { dm: Transfer, pm: Transfer, compute: Compute = .none },
    displaced: struct { space: Space, direction: Direction, index: u3, reg: u4, offset: i6, timing: enum(u1) { pre, post }, condition: Condition = .always, compute: Compute = .none },
    shift_transfer: struct { condition: Condition = .always, shift: Shift, space: Space, transfer: Transfer },
    store_immediate: struct { space: Space, index: u3, modifier: u3, value: u32 },
    nop,
    idle,
    immediate: struct { reg: u8, value: u32 },
    direct: struct { space: Space, direction: Direction, reg: u8, address: u32 },
    indexed: struct { space: Space, direction: Direction, reg: u8, index: u3, offset: i32 },
    modify: struct { index: u4, offset: i32 },
    system_bit: struct { reg: u4, clear: bool, toggle: bool = false, mask: u32 },
    indirect: struct {
        space: Space,
        direction: Direction,
        reg: u8,
        index: u3,
        modifier: u3,
        timing: enum(u1) { pre, post },
        condition: Condition = .always,
        compute: Compute = .none,
    },
    move: struct { dst: u8, src: u8, condition: Condition = .always, compute: Compute = .none },
    compute: struct { operation: Compute, condition: Condition = .always },
    branch: struct {
        kind: enum(u1) { jump, call },
        loop_abort: bool = false,
        target: Target,
        condition: Condition = .always,
        delayed: bool = false,
    },
    ret: struct { kind: enum(u1) { rts, rti }, condition: Condition = .always, delayed: bool = false, loop_reentry: bool = false },
    counted_loop: struct { count: u16, offset: i24 },
    register_loop: struct { reg: u8, offset: i24 },
    cjump: u24,
    rframe,

    pub fn decode(word: u48) !Instruction {
        const op: u8 = @truncate(word >> 40);
        const reg: u8 = @truncate(word >> 32);
        const data: u32 = @truncate(word);
        const low: u24 = @truncate(word);
        const cond: Condition = @fromBackingInt(@as(u5, @truncate(word >> 33)));
        const delayed = word & (1 << 26) != 0;
        const loop_reentry = op == 10 and word & (1 << 24) != 0;
        const index: u3 = @truncate(op >> 1);
        const dst: u8 = @truncate(word >> 23);
        const modifier: u3 = @truncate(word >> 38);
        const pi: u3 = @truncate(word >> 30);
        const pm: u3 = @truncate(word >> 27);
        const offset: i6 = @bitCast(@as(u6, @truncate(word >> 27)));
        const inst: Instruction = switch (op) {
            0 => if (reg == 128) .idle else .nop,
            1 => .{ .compute = .{ .condition = cond, .operation = try Compute.decode(@truncate(word)) } },
            2 => .{ .shift_immediate = .{ .condition = cond, .shift = try Shift.decode(word) } },
            4 => .{ .compute_modify = .{ .space = if (reg & 64 == 0) .dm else .pm, .index = pi, .modifier = pm, .condition = cond, .compute = try Compute.decode(@truncate(word)) } },
            6, 7 => .{ .branch = .{
                .kind = if (reg & 128 != 0) .call else .jump,
                .loop_abort = reg & 64 != 0,
                .target = if (op == 6) .{ .absolute = low } else .{ .relative = @bitCast(low) },
                .condition = cond,
                .delayed = delayed,
            } },
            8...11 => if (op >= 10 and low & 0x7fffff == 0) .{ .ret = .{ .kind = if (op == 10) .rts else .rti, .condition = cond, .delayed = delayed, .loop_reentry = loop_reentry } } else .{ .branch_compute = .{
                .target = switch (op) {
                    8 => .{ .indirect = .{ .index = pi, .modifier = pm } },
                    9 => .{ .relative = offset },
                    10 => .rts,
                    else => .rti,
                },
                .call = op < 10 and reg & 128 != 0,
                .loop_abort = op < 10 and reg & 64 != 0,
                .loop_reentry = loop_reentry,
                .condition = cond,
                .delayed = delayed,
                .otherwise = word & (1 << 25) != 0,
                .compute = try Compute.decode(@truncate(word)),
            } },
            12 => .{ .counted_loop = .{ .count = @truncate(word >> 24), .offset = @bitCast(low) } },
            13 => .{ .register_loop = .{ .reg = reg, .offset = @bitCast(low) } },
            14 => .{ .conditional_loop = .{ .condition = cond, .offset = @bitCast(low) } },
            15 => .{ .immediate = .{ .reg = reg, .value = data } },
            16...19 => .{ .direct = .{
                .space = if (op & 2 == 0) .dm else .pm,
                .direction = if (op & 1 == 0) .load else .store,
                .reg = reg,
                .address = data,
            } },
            20 => if (reg & 0xf0 == 0x80) .{ .bit_test = .{ .reg = @truncate(reg), .mask = data } } else .{ .system_bit = .{ .reg = @truncate(reg), .clear = reg & 32 != 0, .toggle = reg & 0xf0 == 0x40, .mask = data } },
            22 => if (reg & 0x80 != 0) .{ .bit_reverse = @truncate(reg) } else .{ .modify = .{
                .index = @truncate((reg & 7) | ((reg & 0x40) >> 3)),
                .offset = @bitCast(data),
            } },
            23 => .{ .stack_op = reg },
            24 => .{ .cjump = low },
            25 => .rframe,
            0x20...0x3f => .{ .dual_transfer = .{
                .dm = .{ .index = index, .modifier = modifier, .reg = @truncate(word >> 33), .direction = if (op & 16 == 0) .load else .store },
                .pm = .{ .index = pi, .modifier = pm, .reg = @truncate(dst), .direction = if (reg & 32 == 0) .load else .store },
                .compute = try Compute.decode(@truncate(word)),
            } },
            0x40...0x5f => .{ .indirect = .{
                .space = if (reg & 1 == 0) .dm else .pm,
                .direction = if (data >> 31 == 0) .load else .store,
                .reg = dst,
                .index = index,
                .modifier = @truncate(word >> 38),
                .timing = if (op & 16 == 0) .pre else .post,
                .condition = cond,
                .compute = try Compute.decode(@truncate(word)),
            } },
            0x60...0x6f => .{ .displaced = .{ .space = if (op & 1 == 0) .dm else .pm, .direction = if (reg & 128 == 0) .load else .store, .index = index, .reg = @truncate(dst), .offset = offset, .timing = if (reg & 64 == 0) .pre else .post, .condition = cond, .compute = try Compute.decode(@truncate(word)) } },
            0x70...0x7f => .{ .move = .{
                .dst = dst,
                .src = @truncate(word >> 36),
                .condition = @fromBackingInt(@as(u5, @truncate(word >> 31))),
                .compute = try Compute.decode(@truncate(word)),
            } },
            0x80...0x8f => .{ .shift_transfer = .{ .space = if (reg & 1 == 0) .dm else .pm, .shift = try Shift.decode(word), .condition = cond, .transfer = .{ .index = index, .modifier = modifier, .reg = @truncate(dst), .direction = if (data >> 31 == 0) .load else .store } } },
            0x90...0x9f => .{ .store_immediate = .{ .space = if (reg & 32 == 0) .dm else .pm, .index = index, .modifier = modifier, .value = data } },
            0xa0...0xbf => .{ .indexed = .{
                .space = if (op & 16 == 0) .dm else .pm,
                .direction = if (op & 1 == 0) .load else .store,
                .reg = reg,
                .index = index,
                .offset = @bitCast(data),
            } },
            0xc0...0xff => if (cond == .always) return error.UnsupportedInstruction else .{ .branch_compute = .{
                .target = if (op & 32 != 0) .{ .relative = offset } else .{ .indirect = .{ .index = pi, .modifier = pm } },
                .condition = cond,
                .otherwise = true,
                .else_dm = .{ .index = index, .modifier = modifier, .reg = @truncate(dst), .direction = if (op & 16 == 0) .load else .store },
                .compute = try Compute.decode(@truncate(word)),
            } },
            else => return error.UnsupportedInstruction,
        };
        if (inst.encode() != word) return error.UnsupportedInstruction;
        return inst;
    }

    pub fn encode(self: Instruction) u48 {
        return switch (self) {
            .shift_immediate => |s| 0x020000000000 | flow(s.condition, false) | s.shift.encode(),
            .compute_modify => |m| 0x040000000000 | bits(@backingInt(m.space), 38) | flow(m.condition, false) | bits(m.index, 30) | bits(m.modifier, 27) | m.compute.encode(),
            .branch_compute => |b| b.encode(),
            .conditional_loop => |l| 0x0e0000000000 | flow(l.condition, false) | @as(u24, @bitCast(l.offset)),
            .dual_transfer => |d| 0x200000000000 | bits(@backingInt(d.dm.direction), 44) | bits(d.dm.index, 41) | bits(d.dm.modifier, 38) | bits(d.dm.reg, 33) |
                bits(@backingInt(d.pm.direction), 37) | bits(d.pm.index, 30) | bits(d.pm.modifier, 27) | bits(d.pm.reg, 23) | d.compute.encode(),
            .displaced => |d| 0x600000000000 | bits(d.index, 41) | bits(@backingInt(d.space), 40) | bits(@backingInt(d.direction), 39) | bits(@backingInt(d.timing), 38) |
                flow(d.condition, false) | bits(@as(u6, @bitCast(d.offset)), 27) | bits(d.reg, 23) | d.compute.encode(),
            .shift_transfer => |s| 0x800000000000 | bits(s.transfer.index, 41) | bits(s.transfer.modifier, 38) | flow(s.condition, false) | bits(@backingInt(s.space), 32) |
                bits(@backingInt(s.transfer.direction), 31) | bits(s.transfer.reg, 23) | s.shift.encode(),
            .store_immediate => |s| 0x900000000000 | bits(s.index, 41) | bits(s.modifier, 38) | bits(@backingInt(s.space), 37) | s.value,
            .stack_op => |op| 0x170000000000 | bits(op, 32),
            .nop => 0,
            .bit_test => |t| 0x148000000000 | bits(t.reg, 32) | t.mask,
            .bit_reverse => |i| 0x168000000000 | bits(i, 32),
            .idle => 0x0080_0000_0000,
            .immediate => |i| 0x0f00_0000_0000 | bits(i.reg, 32) | i.value,
            .system_bit => |b| blk: {
                std.debug.assert(!b.toggle or !b.clear);
                break :blk 0x1400_0000_0000 | bits(@intFromBool(b.toggle), 38) | bits(@intFromBool(b.clear), 37) | bits(b.reg, 32) | b.mask;
            },
            .modify => |m| 0x1600_0000_0000 | bits(m.index & 7, 32) |
                bits(m.index >> 3, 38) | @as(u32, @bitCast(m.offset)),
            .direct => |d| 0x1000_0000_0000 | bits(@backingInt(d.space), 41) |
                bits(@backingInt(d.direction), 40) | bits(d.reg, 32) | d.address,
            .indexed => |i| 0xa000_0000_0000 | bits(@backingInt(i.space), 44) |
                bits(i.index, 41) | bits(@backingInt(i.direction), 40) |
                bits(i.reg, 32) | @as(u32, @bitCast(i.offset)),
            .indirect => |i| 0x4000_0000_0000 | bits(@backingInt(i.timing), 44) |
                bits(i.index, 41) | bits(i.modifier, 38) | bits(@backingInt(i.condition), 33) |
                bits(@backingInt(i.space), 32) | bits(@backingInt(i.direction), 31) |
                bits(i.reg, 23) | i.compute.encode(),
            .move => |m| 0x7000_0000_0000 | bits(m.src, 36) |
                bits(@backingInt(m.condition), 31) | bits(m.dst, 23) | m.compute.encode(),
            .compute => |c| 0x0100_0000_0000 | bits(@backingInt(c.condition), 33) | c.operation.encode(),
            .branch => |b| bits(@backingInt(b.kind), 39) | bits(@intFromBool(b.loop_abort), 38) | flow(b.condition, b.delayed) |
                switch (b.target) {
                    .absolute => |a| @as(u48, 0x0600_0000_0000) | a,
                    .relative => |r| @as(u48, 0x0700_0000_0000) | @as(u24, @bitCast(r)),
                },
            .ret => |r| blk: {
                std.debug.assert(!r.loop_reentry or r.kind == .rts);
                break :blk 0x0a00_0000_0000 | bits(@backingInt(r.kind), 40) | flow(r.condition, r.delayed) | bits(@intFromBool(r.loop_reentry), 24);
            },
            .counted_loop => |l| 0x0c00_0000_0000 | bits(l.count, 24) | @as(u24, @bitCast(l.offset)),
            .register_loop => |l| 0x0d00_0000_0000 | bits(l.reg, 32) | @as(u24, @bitCast(l.offset)),
            .cjump => |a| 0x1804_0000_0000 | @as(u48, a),
            .rframe => 0x1900_0000_0000,
        };
    }

    fn flow(condition: Condition, delayed: bool) u48 {
        return bits(@backingInt(condition), 33) | bits(@intFromBool(delayed), 26);
    }

    fn bits(value: u48, comptime shift: u6) u48 {
        return value << shift;
    }
};

fn check(expected: u48, instruction: Instruction) !void {
    try std.testing.expectEqual(expected, instruction.encode());
    try std.testing.expectEqualDeep(instruction, try Instruction.decode(expected));
}

test "VisualDSP++ toggle, loop reentry and conditional DM transfers" {
    try check(0x144c00080000, .{ .system_bit = .{ .reg = 12, .clear = false, .toggle = true, .mask = 0x80000 } });
    try check(0x0a3e05000000, .{ .ret = .{ .kind = .rts, .delayed = true, .loop_reentry = true } });
    try check(0x0a3e01029000, .{ .branch_compute = .{ .target = .rts, .loop_reentry = true, .compute = .{ .unary = .{ .op = .inc, .dst = 0, .x = 0 } } } });
    try check(0xf98001021220, .{ .branch_compute = .{
        .target = .{ .relative = 0 },
        .otherwise = true,
        .condition = .eq,
        .else_dm = .{ .index = 4, .modifier = 6, .reg = 2, .direction = .store },
        .compute = .{ .unary = .{ .op = .pass, .dst = 2, .x = 2 } },
    } });
    try check(0xffc4058cab80, .{ .branch_compute = .{
        .target = .{ .relative = 0 },
        .otherwise = true,
        .condition = .le,
        .else_dm = .{ .index = 7, .modifier = 7, .reg = 11, .direction = .store },
        .compute = .{ .unary = .{ .op = .float, .dst = 11, .x = 8 } },
    } });
    try std.testing.expectError(error.UnsupportedInstruction, Instruction.decode(0x146c00080000));
}

test "FFT arithmetic destinations match VisualDSP++ encodings" {
    try check(0x013e007fe545, .{ .compute = .{ .operation = .{ .extended = .{ .op = .mul_add_sub, .dst = 5, .secondary = 14, .difference = 15, .x = 4, .y = 5 } } } });
    try check(0x013e000f3113, .{ .compute = .{ .operation = .{ .extended = .{ .op = .fadd_sub, .dst = 1, .secondary = 3, .x = 1, .y = 3 } } } });
}

test "register shift fields match VisualDSP++ encodings" {
    try check(0x013e00204182, .{ .compute = .{ .operation = .{ .extended = .{ .op = .ashift, .dst = 1, .x = 8, .y = 2 } } } });
    try check(0x013e002cc014, .{ .compute = .{ .operation = .{ .extended = .{ .op = .btst, .dst = 0, .x = 1, .y = 4 } } } });
    try std.testing.expectError(error.UnsupportedCompute, Instruction.decode(0x013e002cc114));
    try std.testing.expectError(error.UnsupportedCompute, Instruction.decode(0x013e00280201));
}

test "typed parallel transfers, shifts and control operations" {
    try check(0x39732d802000, .{ .dual_transfer = .{
        .dm = .{ .index = 4, .modifier = 5, .reg = 9, .direction = .store },
        .pm = .{ .index = 4, .modifier = 5, .reg = 11, .direction = .store },
        .compute = .{ .binary = .{ .op = .sub, .dst = 0, .x = 0, .y = 0 } },
    } });
    try check(0x090c2402a000, .{ .branch_compute = .{ .condition = .ms, .delayed = true, .target = .{ .relative = 4 }, .compute = .{ .unary = .{ .op = .dec, .dst = 0, .x = 0 } } } });
    try check(0x043ff8000000, .{ .compute_modify = .{ .space = .dm, .index = 7, .modifier = 7 } });
    try check(0x0e0400000002, .{ .conditional_loop = .{ .condition = .le, .offset = 2 } });
    try check(0x023e00330c0c, .{ .shift_immediate = .{ .shift = .{ .op = .btst, .dst = 0, .x = 12, .immediate = 12 } } });
    try check(0x89be020009cc, .{ .shift_transfer = .{ .space = .dm, .shift = .{ .op = .lshift, .dst = 12, .x = 12, .immediate = 9 }, .transfer = .{ .index = 4, .modifier = 6, .reg = 4, .direction = .load } } });
    try check(0x687e09000000, .{ .displaced = .{ .space = .dm, .index = 4, .offset = 1, .timing = .post, .direction = .load, .reg = 2 } });
    try check(0x148b00001000, .{ .bit_test = .{ .reg = 11, .mask = 0x1000 } });
    try check(0x990012345678, .{ .store_immediate = .{ .index = 4, .modifier = 4, .space = .dm, .value = 0x12345678 } });
    try check(0x013e001c0b0c, .{ .compute = .{ .condition = .always, .operation = .{ .extended = .{ .op = .sub_product, .dst = 11, .x = 0, .y = 12 } } } });
}

test "control transfers and loop" {
    try check(0x142b00001000, .{ .system_bit = .{ .reg = 11, .clear = true, .mask = 0x1000 } });
    try check(0x142d00000800, .{ .system_bit = .{ .reg = 13, .clear = true, .mask = 0x800 } });
    try check(0x142900000800, .{ .system_bit = .{ .reg = 9, .clear = true, .mask = 0x800 } });
    try check(0x140d00000800, .{ .system_bit = .{ .reg = 13, .clear = false, .mask = 0x800 } });
    try check(0x140b00001000, .{ .system_bit = .{ .reg = 11, .clear = false, .mask = 0x1000 } });
    try check(0x0b3e00000000, .{ .ret = .{ .kind = .rti } });
    try check(0x0d0200000004, .{ .register_loop = .{ .reg = 2, .offset = 4 } });
    try check(0x0d0c00000002, .{ .register_loop = .{ .reg = 12, .offset = 2 } });
    try check(0x0ddc00000003, .{ .register_loop = .{ .reg = 0xdc, .offset = 3 } });
    try check(0x0640040091cb, .{ .branch = .{ .kind = .jump, .loop_abort = true, .condition = .eq, .delayed = true, .target = .{ .absolute = 0x91cb } } });
    try check(0x094002002012, .{ .branch_compute = .{ .loop_abort = true, .condition = .eq, .otherwise = true, .target = .{ .relative = 0 }, .compute = .{ .binary = .{ .op = .sub, .dst = 0, .x = 1, .y = 2 } } } });
    try check(0x597e04040202, .{ .indirect = .{
        .space = .dm,
        .direction = .load,
        .reg = 8,
        .index = 4,
        .modifier = 5,
        .timing = .post,
        .compute = .{ .binary = .{ .op = .bit_and, .dst = 2, .x = 0, .y = 2 } },
    } });
    try check(0, .nop);
    try check(0x008000000000, .idle);
    try check(0x060000008118, .{ .branch = .{ .kind = .jump, .condition = .eq, .target = .{ .absolute = 0x8118 } } });
    try check(0x063e04008044, .{ .branch = .{ .kind = .jump, .delayed = true, .target = .{ .absolute = 0x8044 } } });
    try check(0x07be00ffff9d, .{ .branch = .{ .kind = .call, .target = .{ .relative = -99 } } });
    try check(0x07200000001c, .{ .branch = .{ .kind = .jump, .condition = .ne, .target = .{ .relative = 28 } } });
    try check(0x0a3e00000000, .{ .ret = .{ .kind = .rts } });
    try check(0x0b3e04000000, .{ .ret = .{ .kind = .rti, .delayed = true } });
    try check(0x0c0014000001, .{ .counted_loop = .{ .count = 20, .offset = 1 } });
    try check(0x18040000812c, .{ .cjump = 0x812c });
    try check(0x190000000000, .rframe);
}

test "register and memory transfers" {
    try check(0x1607fffffffe, .{ .modify = .{ .index = 7, .offset = -2 } });
    try check(0x160700000003, .{ .modify = .{ .index = 7, .offset = 3 } });
    try check(0x164400000005, .{ .modify = .{ .index = 12, .offset = 5 } });
    try check(0x0f1000020000, .{ .immediate = .{ .reg = 0x10, .value = 0x20000 } });
    try check(0x704f80000000, .{ .move = .{ .src = 4, .dst = 0 } });
    try check(0x10010000002f, .{ .direct = .{ .space = .dm, .direction = .load, .reg = 1, .address = 0x2f } });
    try check(0x136300008150, .{ .direct = .{ .space = .pm, .direction = .store, .reg = 0x63, .address = 0x8150 } });
    try check(0xad02fffffffc, .{ .indexed = .{ .space = .dm, .direction = .store, .reg = 2, .index = 6, .offset = -4 } });
    try check(0x5ffe81000000, .{ .indirect = .{ .space = .dm, .direction = .store, .reg = 2, .index = 7, .modifier = 7, .timing = .post } });
    try check(0x4dfe0e021440, .{ .indirect = .{
        .space = .dm,
        .direction = .load,
        .reg = 0x1c,
        .index = 6,
        .modifier = 7,
        .timing = .pre,
        .compute = .{ .unary = .{ .op = .pass, .dst = 4, .x = 4 } },
    } });
}

test "integer and floating point compute" {
    try check(0x013e00043330, .{ .compute = .{ .operation = .{ .unary = .{ .op = .bit_not, .dst = 3, .x = 3 } } } });
    try check(0x013e00022000, .{ .compute = .{ .operation = .{ .unary = .{ .op = .neg, .dst = 0, .x = 0 } } } });
    try check(0x013e0017042f, .{ .compute = .{ .operation = .{ .binary = .{ .op = .mul_ssi, .dst = 4, .x = 2, .y = 15 } } } });
    try check(0x013e00140228, .{ .compute = .{ .operation = .{ .binary = .{ .op = .mul_uui, .dst = 2, .x = 2, .y = 8 } } } });
    try check(0x013e00200104, .{ .compute = .{ .operation = .{ .binary = .{ .op = .lshift, .dst = 1, .x = 0, .y = 4 } } } });
    try check(0x013e00082c8c, .{ .compute = .{ .operation = .{ .binary = .{ .op = .fsub, .dst = 12, .x = 8, .y = 12 } } } });
    try check(0x010200081cc8, .{ .compute = .{ .condition = .lt, .operation = .{ .binary = .{ .op = .fadd, .dst = 12, .x = 12, .y = 8 } } } });
    try check(0x013e000cd2c0, .{ .compute = .{ .operation = .{ .unary = .{ .op = .trunc, .dst = 2, .x = 12 } } } });
    try check(0x013e000ca220, .{ .compute = .{ .operation = .{ .unary = .{ .op = .float, .dst = 2, .x = 2 } } } });
    try check(0x013e000b0770, .{ .compute = .{ .operation = .{ .unary = .{ .op = .fabs, .dst = 7, .x = 7 } } } });
    try check(0x013e0008a02c, .{ .compute = .{ .operation = .{ .compare = .{ .float = true, .x = 2, .y = 12 } } } });
    try check(0x013e0000a033, .{ .compute = .{ .operation = .{ .compare = .{ .x = 3, .y = 3 } } } });
    try check(0x013e0000133d, .{ .compute = .{ .operation = .{ .binary = .{ .op = .add, .dst = 3, .x = 3, .y = 13 } } } });
    try check(0x010000040880, .{ .compute = .{ .condition = .eq, .operation = .{ .binary = .{ .op = .bit_and, .dst = 8, .x = 8, .y = 0 } } } });
    try check(0x013e00043330, .{ .compute = .{ .operation = .{ .unary = .{ .op = .bit_not, .dst = 3, .x = 3 } } } });
    try check(0x013e00130cc2, .{ .compute = .{ .operation = .{ .binary = .{ .op = .fmul, .dst = 12, .x = 12, .y = 2 } } } });
}
