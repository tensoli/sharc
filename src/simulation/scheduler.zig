const Cpu = @import("../emulator/cpu.zig").Cpu;
const isa = @import("../isa/instruction.zig");

fn pollPeriod(cpu: *const Cpu) u32 {
    const ext = cpu.extended.?;
    if (ext.bus != null or cpu.external_memory != null or cpu.loop != null) return 0;
    const pm = ext.pm;
    const start: usize = cpu.pc;
    if (start + 2 >= pm.len or start + 2 >= 0x20000) return 0;
    const load = isa.Instruction.decode(pm[start]) catch return 0;
    if (load != .direct) return 0;
    const d = load.direct;
    if (d.space != .dm or d.direction != .load or d.reg >= 16 or
        d.address < 0x300 or d.address >= 0x20000 or d.address >= cpu.dm.len) return 0;
    const check = isa.Instruction.decode(pm[start + 1]) catch return 0;
    if (check != .compute or check.compute.condition != .always or check.compute.operation != .unary) return 0;
    const op = check.compute.operation.unary;
    if (op.op != .pass or op.x != d.reg or op.dst != d.reg) return 0;
    const zero = @atomicLoad(u32, &cpu.dm[d.address], .acquire) == 0;
    var pc = cpu.pc + 2;
    for (3..7) |length| {
        if (pc >= pm.len or pc >= 0x20000) return 0;
        const inst = isa.Instruction.decode(pm[pc]) catch return 0;
        if (inst != .branch) return 0;
        const b = inst.branch;
        if (b.kind != .jump or b.delayed or b.loop_abort) return 0;
        const take = switch (b.condition) {
            .always => true,
            .eq => zero,
            .ne => !zero,
            else => return 0,
        };
        pc = if (!take) pc +% 1 else switch (b.target) {
            .absolute => |target| target,
            .relative => |offset| pc +% @as(u24, @bitCast(offset)),
        };
        if (pc == start) return @intCast(length);
    }
    return 0;
}

pub fn run(cpu: *Cpu, n: usize) !void {
    cpu.run(cpu.extended.?.pm, n) catch |err| return if (err == error.StepLimit) {} else err;
    return error.UnexpectedIdle;
}

pub const Clock = struct {
    tick: usize = 0,
    fixed_timer: bool = false,

    fn advance(self: *Clock, cpu: *Cpu, mode: u32, cycles: u64) void {
        if (cycles == 0) return;
        if (mode & 32 != 0 and cpu.dm.len > 0x2a) _ = @atomicRmw(u32, &cpu.dm[0x2a], .Add, @truncate(cycles), .monotonic);
        if (!self.fixed_timer and mode & 2048 != 0 and cpu.dm.len > 0x2d) _ = @atomicRmw(u32, &cpu.dm[0x2d], .Add, @truncate(cycles), .monotonic);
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
        if (cpu.idle and cpu.dm.len >= 0x48 and @atomicLoad(u32, &cpu.dm[0x1c], .acquire) == 0x2a1 and @atomicLoad(u32, &cpu.dm[0x42], .acquire) != 0) {
            const reset = @atomicLoad(u32, &cpu.dm[0x40], .acquire) == 0x8000 and @atomicLoad(u32, &cpu.dm[0x42], .acquire) == 256;
            try @import("../emulator/dma.zig").unpack(cpu);
            if (reset) cpu.loop = null;
            _ = try cpu.serviceInterrupt(0x8000);
        }
    }

    pub fn skipWait(self: *Clock, cpu: *Cpu, max_cycles: u64) !u64 {
        const ext = cpu.extended orelse return 0;
        if (max_cycles == 0 or cpu.idle or cpu.pending != null or cpu.pc >= ext.pm.len or
            cpu.delayed_rounding != null or (ext.selected ^ cpu.mode1) & 0x4fc != 0 or
            (cpu.interrupt != null and cpu.interrupt.?.returning) or
            (cpu.mode1 & 0x1000 != 0 and cpu.imask & cpu.irptl != 0 and cpu.interrupt == null)) return 0;
        const mode = cpu.mode2;
        var cycles: u64 = undefined;
        if (cpu.loop) |l| {
            if (l.condition != null or l.start != l.end or cpu.pc != l.start or @atomicLoad(u48, &ext.pm[cpu.pc], .acquire) != 0 or
                (cpu.external_memory != null and cpu.pc >= 0x20000)) return 0;
            cycles = @min(max_cycles, if (l.remaining == 0) @as(u64, 1) << 32 else l.remaining);
            try run(cpu, @intCast(cycles));
        } else {
            const period = pollPeriod(cpu);
            if (period == 0 or period > max_cycles) return 0;
            cycles = max_cycles - max_cycles % period;
            try run(cpu, period);
            cpu.cycles +%= cycles - period;
        }
        self.advance(cpu, mode, cycles);
        return cycles;
    }

    pub fn skipLoop(self: *Clock, cpu: *Cpu) !bool {
        const l = cpu.loop orelse return false;
        if (l.remaining <= 10000 or l.condition != null or cpu.pending != null or
            l.start != l.end or cpu.pc != l.start or @atomicLoad(u48, &cpu.extended.?.pm[l.start], .acquire) != 0) return false;
        const before = cpu.cycles;
        try run(cpu, l.remaining);
        self.advance(cpu, cpu.mode2, cpu.cycles -% before);
        return true;
    }
};

test "bounded counted waits match individual steps across timer wrap and loop exit" {
    const std = @import("std");
    var code = [_]u48{0};
    var ext: Cpu.Extended = .{ .pm = &code };
    var left: [0x30]u32 = @splat(0xfffffff0);
    var right = left;
    var fast: Cpu = .{ .extended = &ext, .dm = &left, .mode2 = 0x820, .loop = .{ .start = 0, .end = 0, .remaining = 1001 } };
    var ref = fast;
    ref.dm = &right;
    var clock: Clock = .{};
    var slow: Clock = .{};
    for ([_]u64{ 0, 1, 600, 900 }, [_]u64{ 0, 1, 600, 400 }) |limit, expected| {
        try std.testing.expectEqual(expected, try clock.skipWait(&fast, limit));
        for (0..expected) |_| try slow.step(&ref);
        try std.testing.expectEqualDeep(ref, fast);
        try std.testing.expectEqual(slow.tick, clock.tick);
    }
    fast.pc = 0;
    fast.loop = .{ .start = 0, .end = 0, .remaining = 0 };
    try std.testing.expectEqual(10, try clock.skipWait(&fast, 10));
    try std.testing.expectEqual(0xfffffff6, fast.loop.?.remaining);
}

test "polling advances only complete stable local iterations" {
    const std = @import("std");
    var pm = [_]u48{ 0x100500000301, 0x013e00021550, 0x072000000002, 0x073e00000002, 0x073e00000002, 0x073e00fffffb };
    var ext: Cpu.Extended = .{ .pm = &pm };
    var left: [0x302]u32 = @splat(0);
    var right = left;
    var fast: Cpu = .{ .extended = &ext, .dm = &left, .mode2 = 0x820, .astat_other = 10 };
    fast.regs[5] = 77;
    fast.reg_low[5] = 5;
    var ref = fast;
    ref.dm = &right;
    var clock: Clock = .{ .fixed_timer = true };
    var slow = clock;
    try std.testing.expectEqual(0, try clock.skipWait(&fast, 4));
    try std.testing.expectEqual(595, try clock.skipWait(&fast, 599));
    for (0..595) |_| try slow.step(&ref);
    try std.testing.expectEqualDeep(ref, fast);
    try std.testing.expectEqual(slow.tick, clock.tick);
    left[0x301] = 1;
    try std.testing.expectEqual(0, try clock.skipWait(&fast, 600));
    left[0x301] = 0;
    for ([_]u32{ 0x2a, 0x10a, 0x302, 0x20000, 0x200004a }) |address| {
        pm[0] = 0x100500000000 | @as(u48, address);
        try std.testing.expectEqual(0, try clock.skipWait(&fast, 600));
    }
    pm[0] = 0x100500000301;
    fast.mode1 = 0x1000;
    fast.imask = 0x800;
    fast.irptl = 0x800;
    try std.testing.expectEqual(0, try clock.skipWait(&fast, 600));
    fast.irptl = 0;
    fast.pending = .{ .target = 0, .slots = 2 };
    try std.testing.expectEqual(0, try clock.skipWait(&fast, 600));
    try std.testing.expectEqual(595, fast.cycles);
}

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
