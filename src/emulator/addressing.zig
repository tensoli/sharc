const Cpu = @import("cpu.zig").Cpu;
const isa = @import("../isa/instruction.zig");
pub fn modified(self: *const Cpu, idx: u8, delta: u32) u32 {
    var result = self.regs[16 + idx] +% delta;
    if (self.extended) |ext| {
        const len = ext.length[idx];
        const base = ext.base[idx];
        if (len != 0 and result -% base >= len) {
            result = if (@as(i32, @bitCast(delta)) < 0) result +% len else result -% len;
        }
    }
    return if (idx >= 8) result & 0xffffff else result;
}

pub fn addressed(self: *const Cpu, next: *Cpu, idx: u8, delta: u32, post_modify: bool, reg: u8, store: bool) !void {
    const address = self.regs[16 + idx];
    if (post_modify) next.regs[16 + idx] = modified(self, idx, delta);
    try @import("memory.zig").access(self, next, idx >= 8, if (post_modify) address else address +% delta, reg, store);
}

pub fn post(self: *const Cpu, next: *Cpu, bank: u8, t: isa.Transfer) !void {
    try addressed(self, next, bank + t.index, self.regs[32 + bank + t.modifier], true, t.reg, t.direction == .store);
}
