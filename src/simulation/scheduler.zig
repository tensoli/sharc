const Cpu = @import("../emulator/cpu.zig").Cpu;

pub fn run(cpu: *Cpu, n: usize) !void {
    cpu.run(cpu.extended.?.pm, n) catch |err| return if (err == error.StepLimit) {} else err;
    return error.UnexpectedIdle;
}

pub const Clock = struct {
    tick: usize = 0,
    fixed_timer: bool = false,

    fn advance(self: *Clock, cpu: *Cpu, mode: u32, cycles: u64) void {
        if (mode & 32 != 0 and cpu.dm.len > 0x2a) cpu.dm[0x2a] +%= @truncate(cycles);
        if (!self.fixed_timer and mode & 2048 != 0 and cpu.dm.len > 0x2d) cpu.dm[0x2d] +%= @truncate(cycles);
        self.tick += @intCast(cycles);
    }

    pub fn step(self: *Clock, cpu: *Cpu) !void {
        if (cpu.idle) return;
        const before = cpu.cycles;
        const mode = cpu.mode2;
        const fetch = if (cpu.external_memory) |ram| ram.fetchCycles(cpu.pc) else 1;
        self.advance(cpu, mode, fetch);
        run(cpu, 1) catch |err| if (err != error.UnexpectedIdle) return err;
        self.advance(cpu, mode, cpu.cycles -% before - fetch);
        if (cpu.idle and cpu.dm.len >= 0x48 and cpu.dm[0x1c] == 0x2a1 and cpu.dm[0x42] != 0) {
            const reset = cpu.dm[0x40] == 0x8000 and cpu.dm[0x42] == 256;
            try @import("../emulator/dma.zig").unpack(cpu);
            if (reset) cpu.loop = null;
            _ = try cpu.serviceInterrupt(0x8000);
        }
    }

    pub fn skipLoop(self: *Clock, cpu: *Cpu) !bool {
        const l = cpu.loop orelse return false;
        if (l.remaining <= 10000 or l.condition != null or cpu.pending != null or
            l.start != l.end or cpu.pc != l.start or cpu.extended.?.pm[l.start] != 0) return false;
        const before = cpu.cycles;
        try run(cpu, l.remaining);
        self.advance(cpu, cpu.mode2, cpu.cycles -% before);
        return true;
    }
};

test "idle completes packed program DMA and dispatches its vector" {
    const std = @import("std");
    var dm: [0x60]u32 = @splat(0);
    var pm: [8]u48 = @splat(0);
    pm[0] = @import("../isa/instruction.zig").Instruction.encode(.idle);
    dm[0x1c] = 0x2a1;
    dm[0x40..0x43].* = .{ 4, 0, 1 };
    dm[0x45..0x48].* = .{ 0x50, 1, 3 };
    dm[0x50..0x53].* = .{ 0x5678, 0x1234, 0xabcd };
    var ext: Cpu.Extended = .{ .pm = &pm };
    var cpu: Cpu = .{ .extended = &ext, .dm = &dm, .mode1 = 0x1000, .imask = 0x10000 };
    var clock: Clock = .{};
    try clock.step(&cpu);
    try std.testing.expectEqual(0xabcd12345678, pm[4]);
    try std.testing.expectEqual(0x53, dm[0x45]);
    try std.testing.expectEqual(0x8040, cpu.pc);
    try std.testing.expect(!cpu.idle);
}

test "external fetch precedes timer reads and data stalls advance the board clock" {
    const std = @import("std");
    const Instruction = @import("../isa/instruction.zig").Instruction;
    const a = std.testing.allocator;
    const pm = try a.alloc(u48, 0x20003);
    defer a.free(pm);
    const dm = try a.alloc(u32, 0x20001);
    defer a.free(dm);
    var ext: Cpu.Extended = .{ .pm = pm };
    var cpu: Cpu = .{ .pc = 0x20000, .extended = &ext, .dm = dm, .mode2 = 0x820, .external_memory = .{} };
    var clock: Clock = .{ .fixed_timer = true };
    dm[0x2a] = 0xfffffffe;
    dm[0x2d] = 60000;
    dm[0x20000] = 123;
    pm[0x20000] = Instruction.encode(.{ .direct = .{ .space = .dm, .direction = .load, .address = 0x2a, .reg = 0 } });
    pm[0x20001] = Instruction.encode(.{ .direct = .{ .space = .dm, .direction = .load, .address = 0x20000, .reg = 1 } });
    pm[0x20002] = 0;
    try clock.step(&cpu);
    try std.testing.expectEqual(2, cpu.regs[0]);
    try clock.step(&cpu);
    try std.testing.expectEqual(9, clock.tick);
    try std.testing.expectEqual(7, dm[0x2a]);
    try std.testing.expectEqual(60000, dm[0x2d]);
    clock.fixed_timer = false;
    cpu.loop = .{ .start = cpu.pc, .end = cpu.pc, .remaining = 10001 };
    try std.testing.expect(try clock.skipLoop(&cpu));
    try std.testing.expectEqual(40013, clock.tick);
    try std.testing.expectEqual(cpu.cycles, clock.tick);
    try std.testing.expectEqual(100004, dm[0x2d]);
}
