const registers = @import("registers.zig");
const Cpu = @import("cpu.zig").Cpu;
const isa = @import("../isa/instruction.zig");
pub fn advance(next: *Cpu) void {
    next.pc +%= 1;
    if (next.pending) |*p| {
        p.slots -= 1;
        if (p.slots == 0) {
            next.pc = p.target;
            next.pending = null;
        }
    }
}
fn outerLoop(self: *const Cpu) ?@import("cpu.zig").Loop {
    const ext = self.extended orelse return null;
    const floor = if (self.interrupt) |irq| irq.outer_count else 0;
    return if (ext.outer_count > floor) ext.outer[ext.outer_count - 1] else null;
}

fn completeIteration(self: *const Cpu, next: *Cpu, fallthrough: u24) !u24 {
    const l = &next.loop.?;
    if (l.condition) |cond| {
        if (l.remaining == 0) {
            if (l.end -% l.start == 1 and cond != .always and try registers.matches(self, cond)) l.remaining = 1;
            return l.start;
        }
    } else {
        l.remaining -%= 1;
        if (l.remaining != 0) return l.start;
    }
    next.loop = null;
    return fallthrough;
}

pub fn finish(self: *const Cpu, next: *Cpu) !void {
    if (next.loop) |*l| {
        if (l.condition) |cond| {
            if (l.end -% l.start >= 3 and self.pc == l.end -% 2 and cond != .always and try registers.matches(self, cond))
                l.remaining = 1;
        }
        if (self.pc == l.end and next.depth == self.depth)
            next.pc = try completeIteration(self, next, next.pc);
    }
    if (next.loop == null and self.loop != null) {
        if (outerLoop(self)) |outer| {
            self.extended.?.outer_count -= 1;
            next.loop = outer;
        }
    }
}
pub fn jump(self: *const Cpu, next: *Cpu, target: u24, delayed: bool) !void {
    if (next.loop) |loop| {
        if (self.pc >= loop.start and self.pc <= loop.end and (target < loop.start or target > loop.end))
            return error.UnsupportedControlFlow;
    }
    try schedule(self, next, target, delayed);
}

fn schedule(self: *const Cpu, next: *Cpu, target: u24, delayed: bool) !void {
    if (self.pending != null) return error.UnsupportedControlFlow;
    if (delayed) next.pending = .{ .target = target, .slots = 2 } else next.pc = target;
}

pub fn branch(self: *const Cpu, next: *Cpu, b: isa.ComputeBranch) !void {
    const take = try registers.matches(self, b.condition);
    if (take != b.otherwise) {
        try @import("arithmetic.zig").compute(next, b.compute);
        if (b.else_dm) |dm| try @import("addressing.zig").post(self, next, 0, dm);
    }
    if (!take) return;
    const target: u24 = switch (b.target) {
        .relative => |o| self.pc +% @as(u24, @bitCast(@as(i24, o))),
        .indirect => |i| @truncate(self.regs[24 + @as(usize, i.index)] +% self.regs[40 + @as(usize, i.modifier)]),
        .rts, .rti => return ret(self, next, b.target == .rti, b.delayed, b.loop_reentry),
    };
    if (b.else_dm != null) return schedule(self, next, target, false);
    try transfer(self, next, target, b.call, b.delayed, b.loop_abort);
}
pub fn transfer(self: *const Cpu, next: *Cpu, target: u24, call: bool, delayed: bool, loop_abort: bool) !void {
    if (call) {
        if (self.loop) |l| {
            if (self.pc >= l.start and self.pc <= l.end and l.end - self.pc < 3 and
                (delayed or l.start == l.end))
                return error.UnsupportedControlFlow;
        }
        if (next.depth == next.stack.len) return error.StackOverflow;
        next.stack[next.depth] = self.pc +% @as(u24, if (delayed) 3 else 1);
        next.depth += 1;
        return schedule(self, next, target, delayed);
    } else if (loop_abort) {
        const loop = self.loop orelse return error.UnsupportedControlFlow;
        if (loop.end -| self.pc < 3 or (target >= loop.start and target <= loop.end)) return error.UnsupportedControlFlow;
        if (outerLoop(self)) |outer| {
            if (target < outer.start or target > outer.end or (target == outer.end and outer.condition != null)) return error.UnsupportedControlFlow;
        }
        next.loop = null;
    }
    try jump(self, next, target, delayed);
}
pub fn ret(self: *const Cpu, next: *Cpu, rti: bool, delayed: bool, loop_reentry: bool) !void {
    if (next.depth == 0) return error.StackUnderflow;
    const handler = if (self.interrupt) |irq| self.depth == irq.depth else false;
    if (rti != handler) return error.InvalidReturn;
    if (handler) next.interrupt.?.returning = true;
    next.depth -= 1;
    var target = next.stack[next.depth];
    if (!rti) {
        if (self.loop) |l| {
            if (target == l.end +% 1) {
                if (!loop_reentry) return error.InvalidReturn;
                target = try completeIteration(self, next, target);
            }
        }
    }
    try jump(self, next, target, delayed);
}
