const registers = @import("registers.zig");
const seq = @import("sequencer.zig");
const interrupts = @import("interrupts.zig");
const memory = @import("memory.zig");
const timing = @import("timing.zig");
const addressing = @import("addressing.zig");
const shifter = @import("shifter.zig");
const std = @import("std");
const isa = @import("../isa/instruction.zig");
const Instruction = isa.Instruction;
const sport1 = @import("sport1.zig");
pub const Loop = struct { start: u24, end: u24, remaining: u32, condition: ?isa.Condition = null };
const arithmetic = @import("arithmetic.zig");

pub const Cpu = struct {
    pub const Extended = registers.Extended;
    pub const ExternalMemory = timing.ExternalMemory;
    pub const Seed = enum { native, candidate };
    external_memory: ?ExternalMemory = null,
    cycles: u64 = 0,
    extended: ?*Extended = null,
    pc: u24 = 0,
    regs: [48]u32 = @splat(0),
    reg_low: [16]u8 = @splat(0),
    mode1_precision: bool = false,
    delayed_rounding: ?u32 = null,
    recips: Seed = .native,
    rsqrts: Seed = .native,
    dm: []u32 = &.{},
    zero: bool = false,
    negative: bool = false,
    idle: bool = false,
    stack: [30]u24 = @splat(0),
    depth: usize = 0,
    pending: ?struct { target: u24, slots: u2 } = null,
    loop: ?Loop = null,
    mode1: u32 = 0,
    mode2: u32 = 0,
    imask: u32 = 0,
    irptl: u32 = 0,
    interrupt: ?struct { depth: usize, loop: ?Loop, returning: bool = false, status: bool = false, mask: u32, outer_count: usize } = null,
    astat_other: u32 = 0,
    stky: u32 = 0,

    pub fn sport1Transfer(self: *Cpu, input: u32) !u32 {
        return sport1.transfer(self.dm, &self.irptl, input);
    }

    pub fn serviceInterrupt(self: *Cpu, vector_base: u24) !bool {
        return interrupts.service(self, vector_base);
    }
    pub fn run(self: *Cpu, program: []const u48, budget: usize) !void {
        var left = budget;
        while (left > 0) {
            if (self.idle) return;
            if (self.pc >= program.len) return error.ProgramBounds;
            const word = @atomicLoad(u48, &program[self.pc], .acquire);
            if (word == 0 and self.pending == null and self.loop != null) {
                const l = &self.loop.?;
                if (l.condition == null and l.start == self.pc and l.end == self.pc and l.remaining > 1 and left > 1) {
                    const skip: u32 = @intCast(@min(left - 1, l.remaining - 1));
                    timing.fetch(self, self.pc, skip);
                    l.remaining -= skip;
                    left -= skip;
                }
            }
            left -= 1;
            if (word == 0x050000000000 and self.extended != null) {
                const ext = self.extended.?;
                const pc: usize = self.pc;
                if (!ext.allow_cache_sequence or pc < 2 or pc + 1 >= program.len or
                    self.mode2 & 16 == 0 or self.pending == null or self.pending.?.slots != 2 or
                    @atomicLoad(u48, &program[pc - 2], .acquire) != 0x140a00000010 or @atomicLoad(u48, &program[pc - 1], .acquire) != 0x0a3e04000000 or
                    @atomicLoad(u48, &program[pc + 1], .acquire) != 0x142a00000010) return error.UnsupportedInstruction;
                try self.step(0);
                ext.cache_approximations += 1;
            } else try self.step(word);
        }
        if (!self.idle) return error.StepLimit;
    }

    inline fn decode(self: *Cpu, word: u48) !Instruction {
        if (self.extended) |ext| if (ext.decode_cache) |*cache| return cache.decode(self.pc, word);
        return Instruction.decode(word);
    }

    fn step(self: *Cpu, word: u48) !void {
        const inst = try self.decode(word);
        if (try self.executeSimple(inst)) return;
        try self.executeParallel(inst);
    }

    fn executeSimple(self: *Cpu, inst: Instruction) !bool {
        if (self.loop) |l| {
            if (l.condition != null or (self.pc == l.end and l.remaining == 1)) return false;
        }
        if (self.interrupt) |irq| if (irq.returning) return false;
        if (self.delayed_rounding != null) return false;
        if (self.extended) |ext| if ((ext.selected ^ self.mode1) & 0x4fc != 0) return false;
        const pc = self.pc;
        switch (inst) {
            .nop => {},
            .immediate => |i| {
                if (i.reg >= 48) return false;
                try registers.write(self, i.reg, i.value);
            },
            .compute => |c| {
                if (c.operation == .extended or (c.operation == .unary and c.operation.unary.op == .trunc)) return false;
                if (try registers.matches(self, c.condition)) try arithmetic.compute(self, c.operation);
            },
            .move => |m| {
                if (m.compute != .none or m.dst >= 48) return false;
                if (try registers.matches(self, m.condition)) {
                    const low = if (m.src < 16) self.reg_low[m.src] else 0;
                    try registers.write(self, m.dst, try registers.read(self, m.src));
                    if (m.dst < 16) self.reg_low[m.dst] = low;
                }
            },
            .bit_test => |b| {
                const value = try registers.read(self, 0x70 + @as(u8, b.reg));
                self.astat_other &= ~@as(u32, 1 << 18);
                if (value & b.mask == b.mask) self.astat_other |= 1 << 18;
            },
            .modify => |m| self.regs[16 + @as(usize, m.index)] = addressing.modified(self, m.index, @bitCast(m.offset)),
            .branch => |b| {
                if (self.pending != null or self.loop != null or b.kind != .jump or b.loop_abort) return false;
                if (try registers.matches(self, b.condition)) {
                    const target = switch (b.target) {
                        .absolute => |v| v,
                        .relative => |v| pc +% @as(u24, @bitCast(v)),
                    };
                    timing.fetch(self, pc, 1);
                    self.pc = if (b.delayed) pc +% 1 else target;
                    if (b.delayed) self.pending = .{ .target = target, .slots = 2 };
                    return true;
                }
            },
            inline .direct, .indexed => |d, tag| {
                if (d.reg >= 48 or self.external_memory != null) return false;
                const address = if (tag == .direct) d.address else self.regs[@as(usize, if (d.space == .pm) 24 else 16) + d.index] +% @as(u32, @bitCast(d.offset));
                try memory.access(self, self, d.space == .pm, address, d.reg, d.direction == .store);
            },
            inline .indirect, .displaced => |d, tag| {
                if (d.compute != .none or d.reg >= 16 or self.external_memory != null) return false;
                if (try registers.matches(self, d.condition)) {
                    const bank: u8 = if (d.space == .pm) 8 else 0;
                    const idx = bank + d.index;
                    const delta = if (tag == .indirect) self.regs[32 + bank + d.modifier] else @as(u32, @bitCast(@as(i32, d.offset)));
                    const address = self.regs[16 + idx];
                    const updated = addressing.modified(self, idx, delta);
                    try memory.access(self, self, d.space == .pm, if (d.timing == .post) address else address +% delta, d.reg, d.direction == .store);
                    if (d.timing == .post) self.regs[16 + idx] = updated;
                }
            },
            else => return false,
        }
        timing.fetch(self, pc, 1);
        seq.advance(self);
        if (self.loop) |*l| {
            if (pc == l.end) {
                l.remaining -%= 1;
                self.pc = l.start;
            }
        }
        return true;
    }

    fn executeParallel(self: *Cpu, inst: Instruction) !void {
        var next = self.*;
        timing.fetch(&next, self.pc, 1);
        seq.advance(&next);
        switch (inst) {
            .branch_compute => |b| try seq.branch(self, &next, b),
            .shift_immediate => |s| if (try registers.matches(self, s.condition)) try shifter.immediate(&next, s.shift),
            .shift_transfer => |s| if (try registers.matches(self, s.condition)) {
                try shifter.immediate(&next, s.shift);
                try addressing.post(self, &next, if (s.space == .pm) 8 else 0, s.transfer);
            },
            .dual_transfer => |d| {
                try arithmetic.compute(&next, d.compute);
                try addressing.post(self, &next, 8, d.pm);
                try addressing.post(self, &next, 0, d.dm);
            },
            .compute_modify => |m| if (try registers.matches(self, m.condition)) {
                const bank: u8 = if (m.space == .pm) 8 else 0;
                try arithmetic.compute(&next, m.compute);
                next.regs[16 + bank + m.index] = addressing.modified(self, bank + m.index, self.regs[32 + bank + m.modifier]);
            },
            .displaced => |d| if (try registers.matches(self, d.condition)) {
                const bank: u8 = if (d.space == .pm) 8 else 0;
                try arithmetic.compute(&next, d.compute);
                try addressing.addressed(self, &next, bank + d.index, @bitCast(@as(i32, d.offset)), d.timing == .post, d.reg, d.direction == .store);
            },
            .store_immediate => |m| {
                if (m.space == .pm) return error.UnsupportedInstruction;
                const i: u8 = 16 + @as(u8, m.index);
                const addr = self.regs[i];
                if (addr >= self.dm.len) return error.DataBounds;
                timing.data(&next, addr, false, true);
                next.regs[i] = addressing.modified(self, m.index, self.regs[32 + @as(u8, m.modifier)]);
                @atomicStore(u32, &self.dm[addr], m.value, .release);
            },
            .stack_op => |op| switch (op) {
                0x02 => {},
                0x44 => {
                    const loop = self.loop orelse return error.StackUnderflow;
                    const ext = self.extended orelse return error.UnsupportedRegister;
                    ext.lcntr = loop.remaining;
                    next.loop = null;
                },
                0x20 => try interrupts.pushStatus(&next),
                0x10 => try interrupts.popStatus(&next),
                else => return error.UnsupportedInstruction,
            },
            .conditional_loop => |l| {
                if (self.loop != null or self.pending != null or l.offset == 0 or
                    (l.condition != .not_lce and (l.offset == 1 or l.offset == 3))) return error.UnsupportedLoop;
                const end = self.pc +% @as(u24, @bitCast(l.offset));
                next.loop = if (l.condition == .not_lce)
                    .{ .start = next.pc, .end = end, .remaining = try registers.read(self, 0x68) }
                else
                    .{ .start = next.pc, .end = end, .remaining = 0, .condition = l.condition };
            },
            .nop => {},
            .bit_reverse => |i| next.regs[16 + @as(usize, i)] = @bitReverse(self.regs[16 + @as(usize, i)]),
            .bit_test => |w| {
                const mask = w.mask;
                const value = try registers.read(self, 0x70 + @as(u8, w.reg));
                next.astat_other &= ~@as(u32, 1 << 18);
                if (value & mask == mask) next.astat_other |= 1 << 18;
            },
            .idle => next.idle = true,
            .immediate => |i| try registers.write(&next, i.reg, i.value),
            .system_bit => |b| {
                const reg = 0x70 + @as(u8, b.reg);
                const value = try registers.read(self, reg);
                try registers.write(&next, reg, if (b.toggle) value ^ b.mask else if (b.clear) value & ~b.mask else value | b.mask);
            },
            .modify => |m| next.regs[16 + @as(usize, m.index)] = addressing.modified(self, m.index, @bitCast(m.offset)),
            .compute => |c| if (try registers.matches(self, c.condition)) {
                try arithmetic.compute(&next, c.operation);
            },
            .move => |m| if (try registers.matches(self, m.condition)) {
                const value = try registers.read(self, m.src);
                try arithmetic.compute(&next, m.compute);
                try registers.write(&next, m.dst, value);
                if (m.dst < 16 and m.src < 16) next.reg_low[m.dst] = self.reg_low[m.src];
            },
            .direct => |d| {
                try memory.access(self, &next, d.space == .pm, d.address, d.reg, d.direction == .store);
            },
            .indexed => |i| {
                const base = self.regs[@as(usize, if (i.space == .pm) 24 else 16) + i.index];
                try memory.access(self, &next, i.space == .pm, base +% @as(u32, @bitCast(i.offset)), i.reg, i.direction == .store);
            },
            .indirect => |i| if (try registers.matches(self, i.condition)) {
                const bank: u8 = if (i.space == .pm) 8 else 0;
                try arithmetic.compute(&next, i.compute);
                try addressing.addressed(self, &next, bank + i.index, self.regs[32 + bank + i.modifier], i.timing == .post, i.reg, i.direction == .store);
            },
            .branch => |b| if (try registers.matches(self, b.condition)) try seq.transfer(self, &next, switch (b.target) {
                .absolute => |v| v,
                .relative => |v| self.pc +% @as(u24, @bitCast(v)),
            }, b.kind == .call, b.delayed, b.loop_abort),
            .ret => |r| if (try registers.matches(self, r.condition)) try seq.ret(self, &next, r.kind == .rti, r.delayed, r.loop_reentry),
            inline .counted_loop, .register_loop => |l, tag| {
                const count = if (tag == .counted_loop) l.count else try registers.read(self, l.reg);
                if (self.pending != null or l.offset <= 0)
                    return error.UnsupportedLoop;
                next.loop = .{ .start = next.pc, .end = self.pc +% @as(u24, @intCast(l.offset)), .remaining = count };
                if (self.loop) |outer| {
                    const ext = self.extended orelse return error.UnsupportedLoop;
                    if (ext.outer_count == ext.outer.len or next.loop.?.end >= outer.end) return error.UnsupportedLoop;
                    ext.outer[ext.outer_count] = outer;
                    ext.outer_count += 1;
                }
            },
            .cjump => |target| {
                next.regs[2] = self.regs[22];
                next.reg_low[2] = 0;
                next.regs[22] = self.regs[23];
                try seq.jump(self, &next, target, true);
            },
            .rframe => {
                next.regs[23] = self.regs[22];
                try memory.transfer(self, &next, self.regs[22], 22, false);
            },
        }
        try seq.finish(self, &next);
        try interrupts.finish(&next);
        next.delayed_rounding = if ((next.mode1 ^ self.mode1) & 0x18000 != 0) self.mode1 else null;
        if (self.extended) |ext| ext.activateWide(&next.regs, &next.reg_low, self.mode1);
        self.* = next;
    }
};

test "in-place execution agrees with staged execution at every instruction" {
    const program = [_]Instruction{
        .{ .immediate = .{ .reg = 1, .value = 1 } },
        .{ .immediate = .{ .reg = 16, .value = 8 } },
        .{ .immediate = .{ .reg = 32, .value = 1 } },
        .{ .counted_loop = .{ .count = 8, .offset = 3 } },
        .{ .compute = .{ .operation = .{ .binary = .{ .op = .add, .dst = 0, .x = 0, .y = 1 } } } },
        .{ .indirect = .{ .space = .dm, .direction = .store, .reg = 0, .index = 0, .modifier = 0, .timing = .post } },
        .nop,
        .{ .indexed = .{ .space = .dm, .direction = .load, .reg = 2, .index = 0, .offset = -1 } },
        .{ .modify = .{ .index = 0, .offset = -1 } },
        .{ .direct = .{ .space = .dm, .direction = .store, .reg = 2, .address = 5 } },
        .{ .displaced = .{ .space = .dm, .direction = .load, .reg = 3, .index = 0, .offset = -1, .timing = .pre } },
        .{ .bit_test = .{ .reg = 12, .mask = 4 } },
        .{ .branch = .{ .kind = .jump, .target = .{ .relative = 4 }, .delayed = true } },
        .{ .move = .{ .src = 4, .dst = 4 } },
        .{ .move = .{ .src = 4, .dst = 5 } },
        .idle,
        .{ .branch = .{ .kind = .jump, .target = .{ .absolute = 0 }, .condition = .eq } },
        .idle,
    };
    var left: [16]u32 = @splat(0);
    var right = left;
    var actual: Cpu = .{ .dm = &left };
    actual.reg_low[4] = 123;
    var reference = actual;
    reference.dm = &right;
    for (0..64) |_| {
        const inst = program[actual.pc];
        try actual.step(inst.encode());
        try reference.executeParallel(inst);
        try std.testing.expectEqualDeep(reference, actual);
        if (actual.idle) break;
    } else return error.StepLimit;
    try std.testing.expectEqual(program.len, actual.pc);
    try std.testing.expectEqual(123, actual.reg_low[5]);
}

test "dual add and subtract merge flags for quotient correction" {
    var cpu: Cpu = .{};
    cpu.regs[11] = 100;
    cpu.regs[12] = 100;
    try arithmetic.compute(&cpu, .{ .extended = .{ .op = .add_sub, .dst = 12, .secondary = 11, .x = 11, .y = 12 } });
    try std.testing.expect(cpu.zero and !cpu.negative and cpu.astat_other & 8 != 0);
    try std.testing.expectEqual(200, cpu.regs[12]);
    try std.testing.expectEqual(0, cpu.regs[11]);
}

test "MODE1 rounding takes effect after the following instruction" {
    var cpu: Cpu = .{ .mode1_precision = true };
    cpu.regs[0] = 0x3f800000;
    cpu.regs[1] = 0x33800000;
    const add = Instruction.encode(.{ .compute = .{ .operation = .{ .binary = .{ .op = .fadd, .dst = 2, .x = 0, .y = 1 } } } });
    try cpu.step(Instruction.encode(.{ .system_bit = .{ .reg = 11, .mask = 0x10000, .clear = false } }));
    try cpu.step(add);
    try std.testing.expectEqual(128, cpu.reg_low[2]);
    try cpu.step(add);
    try std.testing.expectEqual(0, cpu.reg_low[2]);
    try std.testing.expectEqual(0x3f800000, cpu.regs[2]);
    cpu.regs[0] += 1;
    try cpu.step(add);
    try std.testing.expectEqual(0x3f800002, cpu.regs[2]);
    cpu.mode1 |= 0x8000;
    try cpu.step(add);
    try std.testing.expectEqual(0x3f800001, cpu.regs[2]);
    cpu.regs[0] = 16777217;
    try arithmetic.compute(&cpu, .{ .unary = .{ .op = .float, .dst = 0, .x = 0 } });
    try std.testing.expectEqual(128, cpu.reg_low[0]);
}

test "extended register moves, banks, PM alignment and DM truncation" {
    var pm: [257]u48 = @splat(0);
    var dm: [1]u32 = .{0};
    var ext: Cpu.Extended = .{ .pm = &pm };
    var cpu: Cpu = .{ .mode1_precision = true, .extended = &ext, .dm = &dm };
    cpu.regs[0] = 0x3f800000;
    cpu.reg_low[0] = 3;
    try cpu.step(Instruction.encode(.{ .move = .{ .src = 0, .dst = 1 } }));
    try cpu.step(Instruction.encode(.{ .direct = .{ .space = .pm, .direction = .store, .address = 256, .reg = 1 } }));
    try std.testing.expectEqual(0x3f8000000300, pm[256]);
    try cpu.step(Instruction.encode(.{ .direct = .{ .space = .dm, .direction = .store, .address = 0, .reg = 1 } }));
    try cpu.step(Instruction.encode(.{ .direct = .{ .space = .dm, .direction = .load, .address = 0, .reg = 1 } }));
    try std.testing.expectEqual(0x3f800000, dm[0]);
    try std.testing.expectEqual(0, cpu.reg_low[1]);
    try cpu.step(Instruction.encode(.{ .direct = .{ .space = .pm, .direction = .load, .address = 256, .reg = 1 } }));
    cpu.mode1 = 1024;
    try cpu.step(0);
    try std.testing.expectEqual(0, cpu.reg_low[1]);
    cpu.mode1 = 0;
    try cpu.step(0);
    try std.testing.expectEqual(3, cpu.reg_low[1]);
}

test "unsigned multiply subtract tests the full accumulator sign before quotient correction" {
    var ext: Cpu.Extended = .{ .pm = &.{} };
    var cpu: Cpu = .{ .extended = &ext };
    cpu.regs[0] = 1;
    cpu.regs[12] = 100;
    ext.mr[0] = 96;
    try cpu.step(0x013e001c0b0c);
    try std.testing.expect(try registers.matches(&cpu, .ms));
    try std.testing.expectEqual(96, ext.mr[0]);
    try std.testing.expectEqual(0xfffffffc, cpu.regs[11]);
    ext.mr[1] = 1;
    try cpu.step(0x013e001c0b0c);
    try std.testing.expect(try registers.matches(&cpu, .not_ms));
    try std.testing.expectEqual(0xfffffffc, cpu.regs[11]);
}

test "cache approximation requires opt-in, delayed return and exact surrounding instructions" {
    var pm = [_]u48{ 0x140a00000010, 0x0a3e04000000, 0x050000000000, 0x142a00000010, 0x008000000000 };
    var ext: Cpu.Extended = .{ .pm = &pm };
    var cpu: Cpu = .{ .extended = &ext, .depth = 1 };
    cpu.stack[0] = 4;
    try std.testing.expectError(error.UnsupportedInstruction, cpu.run(&pm, 5));
    try std.testing.expectEqual(2, cpu.pc);
    ext.allow_cache_sequence = true;
    pm[3] = 0;
    try std.testing.expectError(error.UnsupportedInstruction, cpu.run(&pm, 1));
    pm[3] = 0x142a00000010;
    try cpu.run(&pm, 3);
    try std.testing.expectEqual(1, ext.cache_approximations);
    try std.testing.expectEqual(0, cpu.mode2);
    cpu.idle = false;
    cpu.pc = 2;
    cpu.mode2 = 16;
    try std.testing.expectError(error.UnsupportedInstruction, cpu.run(&pm, 1));
}

test "nested DO restores outer count and respects partial NOP budgets" {
    var pm = [_]u48{ 0x0c0002000003, 0x0c000a000001, 0, 0x013e00029000, 0x008000000000 };
    var ext: Cpu.Extended = .{ .pm = &pm };
    var cpu: Cpu = .{ .extended = &ext };
    try std.testing.expectError(error.StepLimit, cpu.run(&pm, 6));
    try std.testing.expectEqual(6, cpu.loop.?.remaining);
    try cpu.run(&pm, 20);
    try std.testing.expectEqual(2, cpu.regs[0]);
    try std.testing.expectEqual(0, ext.outer_count);
    try std.testing.expect(cpu.loop == null);
}

test "SPORT1 receive vector and delayed RTI resume the interrupted loop" {
    var dm: [0xc025]u32 = @splat(0);
    var cpu: Cpu = .{ .dm = &dm, .mode1 = 0x1000, .imask = 0x800, .irptl = 0x808 };
    cpu.regs[0x26] = 1;
    try cpu.step(0x0c0002000001);
    try std.testing.expect(try cpu.serviceInterrupt(0x8000));
    try std.testing.expectEqual(0x802c, cpu.pc);
    try std.testing.expect(cpu.loop == null);
    for ([_]u48{ 0x142b00001000, 0x063e0400913e, 0x142d00000800, 0x142900000800 }) |word|
        try cpu.step(word);
    try std.testing.expectEqual(0x913e, cpu.pc);
    try std.testing.expectEqual(0, cpu.mode1);
    try std.testing.expectEqual(0, cpu.imask);
    try std.testing.expectEqual(8, cpu.irptl);
    for ([_]u48{ 0x11260000c024, 0x140d00000800, 0x140b00001000, 0x0b3e04000000, 0 }) |word|
        try cpu.step(word);
    try std.testing.expect(cpu.interrupt != null);
    try cpu.step(0);
    try std.testing.expectEqual(1, dm[0xc024]);
    try std.testing.expectEqual(0x1000, cpu.mode1);
    try std.testing.expectEqual(0x800, cpu.imask);
    try std.testing.expectEqual(1, cpu.pc);
    try std.testing.expectEqual(0, cpu.depth);
    try std.testing.expect(cpu.interrupt == null);
    try cpu.step(0);
    try std.testing.expectEqual(1, cpu.pc);
    try cpu.step(0);
    try std.testing.expectEqual(2, cpu.pc);
    try std.testing.expect(cpu.loop == null);
}

test "USB precedes SPORT1 and preserves other pending interrupts" {
    var cpu: Cpu = .{ .mode1 = 0x1000, .imask = 0x840, .irptl = 0x841 };
    try std.testing.expect(try cpu.serviceInterrupt(0x8000));
    try std.testing.expectEqual(0x8018, cpu.pc);
    try std.testing.expectEqual(0x801, cpu.irptl);
    try std.testing.expect(!try cpu.serviceInterrupt(0x8000));
    try cpu.step(0x0b3e00000000);
    try std.testing.expect(try cpu.serviceInterrupt(0x8000));
    try std.testing.expectEqual(0x802c, cpu.pc);
    try std.testing.expectEqual(1, cpu.irptl);
}

test "masked and deferred interrupts remain pending" {
    var cpu: Cpu = .{ .irptl = 0x800 };
    try std.testing.expect(!try cpu.serviceInterrupt(0));
    cpu.mode1 = 0x1000;
    try std.testing.expect(!try cpu.serviceInterrupt(0));
    cpu.imask = 0x800;
    try cpu.step(0x063e04008044);
    try std.testing.expect(!try cpu.serviceInterrupt(0));
    try cpu.step(0);
    try cpu.step(0);
    try std.testing.expect(try cpu.serviceInterrupt(0));
    cpu.irptl |= 0x800;
    try std.testing.expect(!try cpu.serviceInterrupt(0));
    try std.testing.expectError(error.InvalidReturn, cpu.step(0x0a3e00000000));
    try cpu.step(0x0b3e00000000);
    try std.testing.expectEqual(0x8044, cpu.pc);
    try std.testing.expect(try cpu.serviceInterrupt(0));
    try std.testing.expectEqual(0, cpu.irptl);
}

test "SPORT1 validates both descriptors before transferring" {
    var dm: [256]u32 = @splat(0);
    var cpu: Cpu = .{ .dm = &dm };
    try std.testing.expectError(error.InactiveChannel, cpu.sport1Transfer(77));
    dm[0x6b] = 0x83;
    dm[0x7b] = 0x87;
    dm[0x80..0x88].* = .{ 0, 1, 1, 0x90, 0, 1, 2, 0x91 };
    dm[0x91] = 42;
    try std.testing.expectError(error.UnsupportedDescriptor, cpu.sport1Transfer(77));
    dm[0x86] = 1;
    dm[0x87] = 0x100;
    try std.testing.expectError(error.DataBounds, cpu.sport1Transfer(77));
    try std.testing.expectEqual(0, dm[0x90]);
    dm[0x87] = 0x91;
    try std.testing.expectEqual(42, try cpu.sport1Transfer(77));
    try std.testing.expectEqual(77, dm[0x90]);
    try std.testing.expectEqual(0, cpu.irptl);
    try std.testing.expectError(error.InactiveChannel, cpu.sport1Transfer(88));
}

test "encoded wrapping addition matches native Zig" {
    const add: Instruction = .{ .compute = .{
        .operation = .{ .binary = .{ .op = .add, .dst = 0, .x = 4, .y = 8 } },
    } };
    const halt: Instruction = .idle;
    const program = [_]u48{ add.encode(), halt.encode() };
    const inputs = [_]u32{ 0, 1, 42, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff };
    for (inputs) |a| {
        for (inputs) |b| {
            var cpu: Cpu = .{};
            cpu.regs[4] = a;
            cpu.regs[8] = b;
            try cpu.run(&program, 2);
            try std.testing.expectEqual(a +% b, cpu.regs[0]);
        }
    }
}

test "call and return execute two delay slots each" {
    var cpu: Cpu = .{};
    try cpu.run(&.{
        0x07be04000004, 0x0f0400000007, 0x0f0800000009, 0x008000000000,
        0x013e00001048, 0x0a3e04000000, 0x013e00029000, 0x013e00029000,
    }, 8);
    try std.testing.expectEqual(18, cpu.regs[0]);
    try std.testing.expectEqual(0, cpu.depth);
}

test "conditional backward branch stops at zero" {
    var cpu: Cpu = .{};
    try cpu.run(&.{ 0x0f0000000003, 0x013e0002a000, 0x072000ffffff, 0x008000000000 }, 8);
    try std.testing.expectEqual(0, cpu.regs[0]);
}

test "universal loop counts latch DAG, length and base registers" {
    var ext: Cpu.Extended = .{ .pm = &.{} };
    var cpu: Cpu = .{ .extended = &ext };
    for ([_]u8{ 0x1c, 0x1d, 0x24, 0x2c, 0x34, 0x4c, 0xdc }) |reg| {
        try registers.write(&cpu, reg, 3);
        try cpu.step(Instruction.encode(.{ .register_loop = .{ .reg = reg, .offset = 1 } }));
        try registers.write(&cpu, reg, 7);
        try std.testing.expectEqual(3, cpu.loop.?.remaining);
        for (0..3) |_| try cpu.step(0);
        try std.testing.expect(cpu.loop == null);
    }
    try std.testing.expectError(error.UnsupportedRegister, cpu.step(0x0dff00000001));
    try cpu.step(0x0d0000000001);
    try cpu.step(0);
    try std.testing.expectEqual(0xffffffff, cpu.loop.?.remaining);
}

test "delayed abort exits only the inner loop and preserves the return stack" {
    var ext: Cpu.Extended = .{ .pm = &.{} };
    var cpu: Cpu = .{ .extended = &ext, .depth = 1 };
    cpu.stack[0] = 123;
    const inc = 0x013e00029000;
    const pm = [_]u48{
        0x0c0002000008, 0x0c0005000005, 0x077e04000005, inc, inc,
        inc,            inc,            inc,            0,   0x008000000000,
    };
    try std.testing.expectError(error.StepLimit, cpu.run(&pm, 3));
    try std.testing.expectEqual(2, cpu.pending.?.slots);
    try std.testing.expectEqual(8, cpu.loop.?.end);
    try std.testing.expectEqual(0, ext.outer_count);
    try cpu.run(&pm, 12);
    try std.testing.expectEqual(6, cpu.regs[0]);
    try std.testing.expectEqual(1, cpu.depth);
    try std.testing.expectEqual(123, cpu.stack[0]);
    try std.testing.expect(cpu.loop == null and cpu.pending == null);
}

test "conditional loop abort uses the incoming flags and respects ELSE" {
    const branch = Instruction.encode(.{ .branch_compute = .{
        .target = .{ .relative = 5 },
        .condition = .eq,
        .loop_abort = true,
        .otherwise = true,
        .compute = .{ .binary = .{ .op = .sub, .dst = 0, .x = 1, .y = 2 } },
    } });
    var cpu: Cpu = .{};
    try cpu.step(0x0c0003000005);
    cpu.regs[1] = 1;
    try cpu.step(branch);
    try std.testing.expectEqual(1, cpu.regs[0]);
    try std.testing.expectEqual(2, cpu.pc);
    cpu.zero = true;
    try cpu.step(branch);
    try std.testing.expectEqual(7, cpu.pc);
    try std.testing.expect(cpu.zero and cpu.loop == null);
    try std.testing.expectError(error.UnsupportedControlFlow, cpu.step(branch));
}

test "abort rejects a target inside the current loop or outside two loops" {
    var ext: Cpu.Extended = .{ .pm = &.{} };
    var cpu: Cpu = .{ .extended = &ext };
    try cpu.step(0x0c0002000009);
    try cpu.step(0x0c0003000005);
    try std.testing.expectError(error.UnsupportedControlFlow, cpu.step(0x077e00000001));
    try std.testing.expectError(error.UnsupportedControlFlow, cpu.step(0x077e00000008));
    try std.testing.expectEqual(1, ext.outer_count);
    try std.testing.expectEqual(6, cpu.loop.?.end);
    try cpu.step(0);
    try cpu.step(0);
    try std.testing.expectError(error.UnsupportedControlFlow, cpu.step(0x077e00000003));
}

test "register loop latches the full count before its register is reused" {
    var cpu: Cpu = .{};
    cpu.regs[2] = 65537;
    try cpu.run(&.{ 0x0d0200000001, 0x013e00029220, 0x008000000000 }, 65539);
    try std.testing.expectEqual(131074, cpu.regs[2]);
    try std.testing.expect(cpu.loop == null);
}

test "counted loop sums words with post modification" {
    var words = [_]u32{ 5, 7, 9 };
    var cpu: Cpu = .{ .dm = &words };
    try cpu.run(&.{
        0x0f2000000001, 0x0c0003000002, 0x503e00800000, 0x013e00001001, 0x008000000000,
    }, 9);
    try std.testing.expectEqual(21, cpu.regs[0]);
    try std.testing.expectEqual(3, cpu.regs[16]);
}

test "BIT TGL flips only selected ASTAT bits" {
    var cpu: Cpu = .{ .zero = true, .negative = true, .astat_other = 0x150008 };
    for ([_]u48{ 0x144c00080000, 0x144c00100000, 0x144c00200000, 0x144c00400000 }) |word| {
        try cpu.step(word);
        try std.testing.expectEqual(0x150008 ^ @as(u32, @truncate(word)), cpu.astat_other);
        try std.testing.expect(cpu.zero and cpu.negative);
        try cpu.step(word);
        try std.testing.expectEqual(0x150008, cpu.astat_other);
    }
}

test "variance branch stores the old F11 only on fallthrough" {
    var dm = [_]u32{0};
    var cpu: Cpu = .{ .dm = &dm, .zero = true, .pc = 8 };
    cpu.regs[8] = 3;
    cpu.regs[11] = 77;
    cpu.regs[39] = 0xffffffff;
    const word = 0xffc4058cab80 | (60 << 27);
    try cpu.step(word);
    try std.testing.expectEqual(4, cpu.pc);
    try std.testing.expectEqual(77, cpu.regs[11]);
    try std.testing.expectEqual(0, dm[0]);
    try std.testing.expectEqual(0, cpu.regs[23]);
    cpu.zero = false;
    try cpu.step(word);
    try std.testing.expectEqual(5, cpu.pc);
    try std.testing.expectEqual(0x40400000, cpu.regs[11]);
    try std.testing.expectEqual(77, dm[0]);
    try std.testing.expectEqual(0xffffffff, cpu.regs[23]);
}

test "indirect conditional jump premodifies PM or postmodifies DM" {
    var dm = [_]u32{123};
    var cpu: Cpu = .{ .dm = &dm, .zero = true };
    cpu.regs[25] = 17;
    cpu.regs[42] = 3;
    cpu.regs[32] = 1;
    const word = 0xc00050000000;
    try cpu.step(word);
    try std.testing.expectEqual(20, cpu.pc);
    try std.testing.expectEqual(17, cpu.regs[25]);
    try std.testing.expectEqual(0, cpu.regs[16]);
    cpu.zero = false;
    try cpu.step(word);
    try std.testing.expectEqual(21, cpu.pc);
    try std.testing.expectEqual(123, cpu.regs[0]);
    try std.testing.expectEqual(1, cpu.regs[16]);
}

test "RTS LR returns from each loop tail position exactly once per iteration" {
    const inc = 0x013e00029000;
    for (2..5) |position| {
        var pm = [_]u48{ 0x0c0003000004, inc, inc, inc, inc, 0x008000000000, 0x0a3e05000000, inc, inc };
        pm[position] = 0x06be00000006;
        var cpu: Cpu = .{};
        try cpu.run(&pm, 32);
        try std.testing.expectEqual(15, cpu.regs[0]);
        try std.testing.expect(cpu.depth == 0 and cpu.loop == null and cpu.pending == null);
        pm[6] = 0x0a3e01029000;
        cpu = .{};
        try cpu.run(&pm, 32);
        try std.testing.expectEqual(12, cpu.regs[0]);
        if (position == 4) {
            pm[6] = 0x0a3e00000000;
            cpu = .{};
            try std.testing.expectError(error.InvalidReturn, cpu.run(&pm, 32));
            try std.testing.expectEqual(1, cpu.depth);
        }
    }
}

test "delayed call before loop tail returns normally to the final instruction" {
    const inc = 0x013e00029000;
    var cpu: Cpu = .{};
    try cpu.run(&.{ 0x0c0003000004, 0x06be04000006, inc, inc, inc, 0x008000000000, 0x0a3e00000000 }, 24);
    try std.testing.expectEqual(9, cpu.regs[0]);
    try std.testing.expect(cpu.depth == 0 and cpu.loop == null);
}

test "carry chains, fixed saturation and average rounding" {
    const equal = std.testing.expectEqual;
    var cpu: Cpu = .{ .astat_other = 8 };
    cpu.regs[1] = 0xffffffff;
    try cpu.step(0x013e00005210);
    try equal(0, cpu.regs[2]);
    try std.testing.expect(cpu.zero and cpu.astat_other & 8 != 0);
    try cpu.step(0x013e00025440);
    try equal(1, cpu.regs[4]);
    try equal(0, cpu.astat_other & 8);
    try cpu.step(0x013e00026220);
    try equal(0xffffffff, cpu.regs[2]);
    cpu.regs[1] = 0x80000000;
    cpu.mode1 = 0x2000;
    try cpu.step(0x013e00030110);
    try equal(0x7fffffff, cpu.regs[1]);
    try equal(18, cpu.astat_other & 18);
    try equal(4, cpu.stky & 4);
    cpu.regs[1] = 0xfffffffd;
    try cpu.step(0x013e00009210);
    try equal(0xfffffffe, cpu.regs[2]);
    cpu.mode1 = 0x8000;
    try cpu.step(0x013e00009210);
    try equal(0xffffffff, cpu.regs[2]);
}

test "fractional products select signed inputs, scaling and tie-even rounding" {
    const equal = std.testing.expectEqual;
    var cpu: Cpu = .{};
    cpu.regs[1] = 0x80000000;
    cpu.regs[2] = 0x80000000;
    try cpu.step(0x013e00148012);
    try equal(0x40000000, cpu.regs[0]);
    try cpu.step(0x013e00168012);
    try equal(0xc0000000, cpu.regs[0]);
    try cpu.step(0x013e00178012);
    try equal(0x80000000, cpu.regs[0]);
    try std.testing.expect(try registers.matches(&cpu, .mv));
    try equal(0, cpu.astat_other & 64);
    cpu.regs[1] = 0x40000000;
    cpu.regs[2] = 3;
    try cpu.step(0x013e00179012);
    try equal(2, cpu.regs[0]);
    cpu.regs[2] = 5;
    try cpu.step(0x013e00179012);
    try equal(2, cpu.regs[0]);
    cpu.regs[1] = 0xffffffff;
    try cpu.step(0x013e00150012);
    try equal(0xfffffffb, cpu.regs[0]);
    cpu.regs[0] = 0x40000000;
    cpu.regs[4] = 0x40000000;
    cpu.regs[10] = 9;
    cpu.regs[12] = 11;
    try cpu.step(0x013e0044a108);
    try equal(0x20000000, cpu.regs[10]);
    try equal(20, cpu.regs[1]);
}

test "80-bit MAC carries across MR1 and keeps register results separate" {
    const equal = std.testing.expectEqual;
    var ext: Cpu.Extended = .{ .pm = &.{} };
    var cpu: Cpu = .{ .extended = &ext };
    cpu.regs[0] = 0xffffffff;
    cpu.regs[1] = 0xffffffff;
    try cpu.step(0x013e0014c001);
    try equal(1, ext.mr[0]);
    try equal(0xfffffffe, ext.mr[1]);
    try cpu.step(0x013e0018c001);
    try equal(1, ext.mr[2]);
    try equal(2, ext.mr[0]);
    try equal(128, cpu.astat_other & 128);
    try cpu.step(0x013e00114000);
    cpu.regs[1] = 7;
    try cpu.step(0x013e001b4001);
    try equal(0xffff, ext.mr[2]);
    try cpu.step(0x013e001b0201);
    try equal(0xfffffff2, cpu.regs[2]);
    try equal(0xfffffff9, ext.mr[0]);
    try cpu.step(0x013e00402300);
    try equal(0xffffffff, cpu.regs[3]);
    cpu.mode1 = 4;
    try cpu.step(0);
    try equal(0, ext.mr[0]);
    try equal(0xfffffff9, ext.mr[4]);
}

test "floating sign, clip, minimum and forced single rounding" {
    const equal = std.testing.expectEqual;
    var cpu: Cpu = .{ .mode1_precision = true };
    cpu.regs[4] = 0x3f800001;
    cpu.reg_low[4] = 128;
    try cpu.step(0x013e000a5040);
    try equal(0x3f800002, cpu.regs[0]);
    try equal(0, cpu.reg_low[0]);
    cpu.mode1 = 0x8000;
    try cpu.step(0x013e000a5040);
    try equal(0x3f800001, cpu.regs[0]);
    try cpu.step(0x013e000a2440);
    try equal(0xbf800001, cpu.regs[4]);
    try equal(128, cpu.reg_low[4]);
    cpu.regs[8] = 0xbf000000;
    try cpu.step(0x013e000e3048);
    try equal(0xbf000000, cpu.regs[0]);
    cpu.regs[4] = 0;
    cpu.reg_low[4] = 0;
    cpu.regs[8] = 0x80000000;
    try cpu.step(0x013e000e1048);
    try equal(0x80000000, cpu.regs[0]);
    cpu.regs[8] = 0x7fc00000;
    try cpu.step(0x013e000e0048);
    try equal(0xffffffff, cpu.regs[0]);
    try equal(255, cpu.reg_low[0]);
    try equal(32, cpu.stky & 32);
}

test "dual add and FFT read aliased inputs before any destination changes" {
    const equal = std.testing.expectEqual;
    var cpu: Cpu = .{ .mode1_precision = true };
    cpu.regs[1] = 0x40000000;
    cpu.regs[3] = 0x40000000;
    try cpu.step(0x013e000f3113);
    try equal(0x40800000, cpu.regs[1]);
    try equal(0, cpu.regs[3]);
    try std.testing.expect(cpu.zero);
    cpu.regs[4] = 0x3f000000;
    cpu.regs[9] = 0x3f800000;
    cpu.regs[13] = 0x40400000;
    try cpu.step(0x013e007fe545);
    try equal(0x40000000, cpu.regs[14]);
    try equal(0x40800000, cpu.regs[5]);
    try equal(0xc0000000, cpu.regs[15]);
    try std.testing.expect(cpu.negative and !cpu.zero);
    try cpu.step(0x013e007d9145);
    try equal(0x40000000, cpu.regs[9]);
    try equal(0x40800000, cpu.regs[1]);
    try equal(0xc0000000, cpu.regs[13]);
}

test "DO UNTIL SZ samples incoming flags at the third-to-last instruction" {
    var cpu: Cpu = .{};
    cpu.regs[1] = 1;
    try cpu.step(0x0e1000000004);
    try cpu.step(0x013e002cc014);
    try cpu.step(0x013e002cc004);
    try cpu.step(0);
    try cpu.step(0);
    try std.testing.expectEqual(1, cpu.pc);
    try cpu.step(0x013e002cc004);
    try cpu.step(0x013e002cc014);
    try cpu.step(0);
    try cpu.step(0);
    try std.testing.expectEqual(5, cpu.pc);
    try std.testing.expect(cpu.loop == null);
}

test "parallel register shift stores the prior value and retains shifter flags" {
    var dm = [_]u32{0};
    var cpu: Cpu = .{ .dm = &dm };
    cpu.regs[1] = 0x80000000;
    cpu.regs[2] = 1;
    try cpu.step(Instruction.encode(.{ .displaced = .{
        .space = .dm,
        .direction = .store,
        .index = 0,
        .reg = 1,
        .offset = 0,
        .timing = .pre,
        .compute = .{ .extended = .{ .op = .ashift, .dst = 1, .x = 1, .y = 2 } },
    } }));
    try std.testing.expectEqual(0x80000000, dm[0]);
    try std.testing.expectEqual(0, cpu.regs[1]);
    try std.testing.expectEqual(0x1800, cpu.astat_other);
}

test "parallel store reads the original register" {
    var words = [_]u32{0};
    var cpu: Cpu = .{ .dm = &words };
    cpu.regs[0] = 9;
    try cpu.step(0x503e80029000);
    try std.testing.expectEqual(9, words[0]);
    try std.testing.expectEqual(10, cpu.regs[0]);
}

test "floating point registers alias integer registers" {
    var cpu: Cpu = .{};
    cpu.regs[12] = @bitCast(@as(f32, 1.5));
    cpu.regs[2] = @bitCast(@as(f32, -4));
    try cpu.step(0x013e00130cc2);
    try std.testing.expectEqual(@as(f32, -6), @as(f32, @bitCast(cpu.regs[12])));
}

test "reject unsupported words and invalid accesses without advancing" {
    var cpu: Cpu = .{};
    try std.testing.expectError(error.UnsupportedInstruction, cpu.step(0xffffffffffff));
    try std.testing.expectError(error.UnsupportedInstruction, cpu.step(0x0b3e01000000));
    try std.testing.expectError(error.StackUnderflow, cpu.step(0x0a3e01000000));
    try std.testing.expectError(error.StackUnderflow, cpu.step(0x0a3e00000000));
    try std.testing.expectError(error.DataBounds, cpu.step(0x503e80029000));
    try std.testing.expectEqual(0, cpu.regs[0]);
    try std.testing.expectEqual(0, cpu.pc);
    try std.testing.expectError(error.StepLimit, cpu.run(&.{0x073e00000000}, 10));
}
