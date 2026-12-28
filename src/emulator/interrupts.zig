const registers = @import("registers.zig");
const Cpu = @import("cpu.zig").Cpu;
const std = @import("std");
const sport1 = @import("sport1.zig");
pub fn service(self: *Cpu, vector_base: u24) !bool {
    if (self.interrupt != null or self.pending != null or self.mode1 & 0x1000 == 0) return false;
    const pending = self.imask & self.irptl;
    const irq: u32 = if (pending & 0x40 != 0) 0x40 else if (pending & sport1.receive_irq != 0) sport1.receive_irq else pending & 0x10000;
    if (irq == 0) return false;
    if (self.depth == self.stack.len) return error.StackOverflow;
    const vector = std.math.add(u24, vector_base, if (irq == 0x40) 0x18 else if (irq == 0x10000) 0x40 else 0x2c) catch return error.ProgramBounds;
    const status = irq == 0x40 and self.extended != null;
    if (status) try pushStatus(self);
    self.stack[self.depth] = self.pc;
    self.depth += 1;
    self.interrupt = .{ .depth = self.depth, .loop = self.loop, .status = status, .mask = irq, .outer_count = if (self.extended) |ext| ext.outer_count else 0 };
    self.loop = null;
    self.irptl &= ~irq;
    self.pc = vector;
    self.idle = false;
    return true;
}

pub fn pushStatus(self: *Cpu) !void {
    const ext = self.extended orelse return error.UnsupportedInstruction;
    if (ext.depth == ext.status.len) return error.StackOverflow;
    ext.status[ext.depth] = .{ self.mode1, try registers.read(self, 0x7c) };
    ext.depth += 1;
}

pub fn popStatus(self: *Cpu) !void {
    const ext = self.extended orelse return error.UnsupportedInstruction;
    if (ext.depth == 0) return error.StackUnderflow;
    ext.depth -= 1;
    const pair = ext.status[ext.depth];
    self.mode1 = pair[0];
    try registers.write(self, 0x7c, (pair[1] & ~@as(u32, 0x780000)) | (self.astat_other & 0x780000));
}

pub fn finish(next: *Cpu) !void {
    if (next.interrupt) |irq| {
        if (irq.returning and next.pending == null) {
            if (irq.status) try popStatus(next);
            next.loop = irq.loop;
            next.interrupt = null;
        }
    }
}
