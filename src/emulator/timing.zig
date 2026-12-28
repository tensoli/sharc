const Cpu = @import("cpu.zig").Cpu;
const std = @import("std");
const Instruction = @import("../isa/instruction.zig").Instruction;

pub const ExternalMemory = struct {
    cas_latency: u8 = 2,
    next_fetch: ?u24 = null,

    pub fn fetchCycles(self: ExternalMemory, pc: u24) u32 {
        if (!external(pc)) return 1;
        if (self.next_fetch == pc and pc % 128 != 0) return 2;
        return 2 + @as(u32, self.cas_latency);
    }
};

fn external(address: u32) bool {
    return address >= 0x20000 and address < 0x1000000;
}

pub fn fetch(cpu: *Cpu, pc: u24, repetitions: u32) void {
    cpu.cycles +%= repetitions;
    const ram = if (cpu.external_memory) |*ram| ram else return;
    if (!external(pc)) {
        ram.next_fetch = null;
        return;
    }
    cpu.cycles +%= ram.fetchCycles(pc) - 1;
    cpu.cycles +%= @as(u64, repetitions - 1) * (1 + @as(u64, ram.cas_latency));
    ram.next_fetch = pc +% 1;
}

pub fn data(cpu: *Cpu, address: u32, pm: bool, store: bool) void {
    const ram = if (cpu.external_memory) |*ram| ram else return;
    if (!external(address)) return;
    ram.next_fetch = null;
    cpu.cycles +%= if (pm) @as(u64, 2) else 1;
    if (!store) cpu.cycles +%= ram.cas_latency;
}

test "external fetches retain burst state across run calls and restart at page boundaries" {
    const pm = try std.testing.allocator.alloc(u48, 0x20084);
    defer std.testing.allocator.free(pm);
    @memset(pm, 0);
    var cpu: Cpu = .{ .pc = 0x20000 };
    try std.testing.expectError(error.StepLimit, cpu.run(pm, 4));
    try std.testing.expectEqual(4, cpu.cycles);
    cpu = .{ .pc = 0x20000, .external_memory = .{} };
    try std.testing.expectError(error.StepLimit, cpu.run(pm, 1));
    try std.testing.expectEqual(4, cpu.cycles);
    try std.testing.expectError(error.StepLimit, cpu.run(pm, 3));
    try std.testing.expectEqual(10, cpu.cycles);
    cpu.pc = 0x2007f;
    try std.testing.expectError(error.StepLimit, cpu.run(pm, 2));
    try std.testing.expectEqual(18, cpu.cycles);
    cpu.pc = 0x8100;
    try std.testing.expectError(error.StepLimit, cpu.run(pm, 4));
    try std.testing.expectEqual(22, cpu.cycles);
    try std.testing.expectEqual(0x8104, cpu.pc);
}

test "external data transfers interrupt instruction bursts and charge only completed accesses" {
    const pm = try std.testing.allocator.alloc(u48, 0x20008);
    defer std.testing.allocator.free(pm);
    const dm = try std.testing.allocator.alloc(u32, 0x20001);
    defer std.testing.allocator.free(dm);
    dm[0x20000] = 17;
    var ext: Cpu.Extended = .{ .pm = pm };
    var cpu: Cpu = .{ .pc = 0x20000, .dm = dm, .extended = &ext, .external_memory = .{} };
    pm[0x20000] = Instruction.encode(.{ .direct = .{ .space = .dm, .direction = .load, .address = 0x20000, .reg = 0 } });
    pm[0x20001] = 0;
    pm[0x20002] = Instruction.encode(.{ .direct = .{ .space = .pm, .direction = .store, .address = 0x20007, .reg = 0 } });
    pm[0x20003] = Instruction.encode(.{ .direct = .{ .space = .pm, .direction = .load, .address = 0x20007, .reg = 1 } });
    pm[0x20004] = Instruction.encode(.{ .store_immediate = .{ .space = .dm, .index = 0, .modifier = 0, .value = 33 } });
    pm[0x20005] = Instruction.encode(.{ .direct = .{ .space = .dm, .direction = .load, .address = 0x20001, .reg = 0 } });
    cpu.regs[16] = 0x20000;
    try std.testing.expectError(error.StepLimit, cpu.run(pm, 5));
    try std.testing.expectEqual(7 + 4 + 4 + 8 + 5, cpu.cycles);
    try std.testing.expectEqual(17, cpu.regs[1]);
    try std.testing.expectEqual(33, dm[0x20000]);
    try std.testing.expectError(error.DataBounds, cpu.run(pm, 1));
    try std.testing.expectEqual(28, cpu.cycles);
}

test "accelerated NOP loops charge the same fetch cycles as single stepping" {
    const pm = try std.testing.allocator.alloc(u48, 0x20002);
    defer std.testing.allocator.free(pm);
    @memset(pm, 0);
    var cpu: Cpu = .{
        .external_memory = .{ .cas_latency = 3 },
        .pc = 0x20000,
        .loop = .{ .start = 0x20000, .end = 0x20000, .remaining = 50 },
    };
    var stepped = cpu;
    try std.testing.expectError(error.StepLimit, cpu.run(pm, 50));
    for (0..50) |_| try std.testing.expectError(error.StepLimit, stepped.run(pm, 1));
    try std.testing.expectEqual(250, cpu.cycles);
    try std.testing.expectEqual(stepped.cycles, cpu.cycles);
    try std.testing.expectEqual(stepped.pc, cpu.pc);
}
