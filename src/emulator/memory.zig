const registers = @import("registers.zig");
const Cpu = @import("cpu.zig").Cpu;
const timing = @import("timing.zig");

pub fn access(self: *const Cpu, next: *Cpu, pm: bool, address: u32, reg: u8, store: bool) !void {
    if (!pm) return transfer(self, next, address, reg, store);
    const ext = self.extended orelse return error.UnsupportedSpace;
    const a = address & 0xffffff;
    if (a < 0x100) return transfer(self, next, a, reg, store);
    if (a >= ext.pm.len) return error.ProgramBounds;
    timing.data(next, a, true, store);
    if (reg == 0xdb) {
        if (store) ext.pm[a] = ext.px else ext.px = ext.pm[a];
    } else if (store) {
        ext.pm[a] = @as(u48, try registers.read(self, reg)) << 16;
        if (reg < 16 and self.mode1_precision) ext.pm[a] |= @as(u48, self.reg_low[reg]) << 8;
    } else {
        try registers.write(next, reg, @truncate(ext.pm[a] >> 16));
        if (reg < 16 and self.mode1_precision) next.reg_low[reg] = @truncate(ext.pm[a] >> 8);
    }
}

pub fn transfer(self: *const Cpu, next: *Cpu, address: u32, reg: u8, store: bool) !void {
    if (self.extended) |ext| if (ext.bus) |bus| {
        if (try bus.access(bus.context, address, if (store) try registers.read(self, reg) else null)) |value| {
            timing.data(next, address, false, store);
            if (!store) try registers.write(next, reg, value);
            return;
        }
    };
    if (address >= self.dm.len) return error.DataBounds;
    timing.data(next, address, false, store);
    if (!store) return registers.write(next, reg, self.dm[address]);
    const value = try registers.read(self, reg);
    if (self.extended != null and address == 0x1c and value == 0x205) {
        try @import("dma.zig").copy(self.dm);
    }
    self.dm[address] = value;
}
