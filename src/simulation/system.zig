const std = @import("std");
const Cpu = @import("../emulator/cpu.zig").Cpu;
const elf = @import("../elf/program.zig");
const listing = @import("../listing.zig");
const prom = @import("../loader/prom.zig");
pub const Bus = @import("../emulator/bus.zig").Bus;
pub const scheduler = @import("scheduler.zig");
pub const Pdiusbd12 = @import("pdiusbd12.zig");
test {
    _ = scheduler;
    _ = Pdiusbd12;
}

pub const Multiprocessor = struct {
    processors: []Cpu,
    shared: []u32,
    base: u32,

    pub fn access(self: Multiprocessor, addr: u32, write: ?u32) !?u32 {
        const cell = if (addr >= 0x100 and addr / 256 <= self.processors.len) blk: {
            const dm = self.processors[addr / 256 - 1].dm;
            if (addr % 256 >= dm.len) return error.DataBounds;
            break :blk &dm[addr % 256];
        } else if (addr >= self.base and addr - self.base < self.shared.len)
            &self.shared[addr - self.base]
        else
            return null;
        if (write) |v| {
            @atomicStore(u32, cell, v, .release);
            return v;
        }
        return @atomicLoad(u32, cell, .acquire);
    }
};

pub const Layout = struct {
    pm_words: usize = 0x100000,
    dm_words: usize = 0x400000,
};

pub fn create(arena: std.mem.Allocator, layout: Layout) !Cpu {
    const ext = try arena.create(Cpu.Extended);
    ext.* = .{
        .pm = try arena.alloc(u48, layout.pm_words),
        .allow_cache_sequence = true,
        .decode_cache = try @import("../emulator/decode_cache.zig").Cache.init(arena, layout.pm_words),
    };
    @memset(ext.pm, 0xffffffffffff);
    const dm = try arena.alloc(u32, layout.dm_words);
    @memset(dm, 0);
    return .{ .extended = ext, .dm = dm };
}

fn install(cpu: *Cpu, segments: []const listing.Segment, entry: u24) !void {
    const pm = cpu.extended.?.pm;
    var found = false;
    for (segments) |segment| {
        const end = segment.base + segment.code.len / 6;
        if (end > pm.len) return error.ProgramBounds;
        if (entry >= segment.base and entry < end) found = true;
        for (pm[segment.base..end], 0..) |*word, i| word.* = segment.word(@intCast(segment.base + i));
    }
    if (!found) return error.InvalidEntry;
    cpu.pc = entry;
}

pub fn loadProm(arena: std.mem.Allocator, image: prom.Image, layout: Layout) !Cpu {
    var cpu = try create(arena, layout);
    try install(&cpu, image.segments, 0x8005);
    for (image.data) |block| {
        if (@as(usize, block.addr) + block.count > cpu.dm.len) return error.DataBounds;
        const dst = cpu.dm[block.addr..][0..block.count];
        if (block.payload.len == 0) {
            @memset(dst, 0);
        } else for (dst, 0..) |*v, i| {
            v.* = std.mem.readInt(u32, block.payload[i * 6 + 2 ..][0..4], .little);
        }
    }
    if (cpu.dm.len > 3) cpu.dm[3] = @as(u32, image.processor) << 8;
    cpu.regs[38] = 1;
    cpu.regs[39] = 0xffffffff;
    cpu.regs[46] = 1;
    cpu.regs[47] = 0xffffffff;
    return cpu;
}

pub fn loadElf(arena: std.mem.Allocator, bytes: []const u8, layout: Layout) !Cpu {
    const segments = try elf.segments(arena, bytes);
    var cpu = try create(arena, layout);
    const entry = try elf.loadData(bytes, cpu.dm);
    try install(&cpu, segments, entry);
    return cpu;
}

pub fn nextProcessor(processors: []const Cpu) ?usize {
    var selected: ?usize = null;
    for (processors, 0..) |*cpu, i| {
        if (cpu.idle) continue;
        if (selected == null or cpu.cycles < processors[selected.?].cycles) selected = i;
    }
    return selected;
}

test "decoded pages follow writable program memory and reject invalid replacements" {
    const Instruction = @import("../isa/instruction.zig").Instruction;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cpu = try create(arena.allocator(), .{ .pm_words = 257, .dm_words = 0 });
    const ext = cpu.extended.?;
    const pages = ext.decode_cache.?.pages;
    try std.testing.expect(pages[0] == null and pages[1] == null);
    cpu.pc = 256;
    ext.pm[256] = 0;
    try scheduler.run(&cpu, 1);
    try std.testing.expect(pages[0] == null and pages[1] != null);
    for ([_]u32{ 42, 42, 85 }) |value| {
        cpu.pc = 256;
        cpu.regs[1] = 0;
        ext.pm[256] = Instruction.encode(.{ .immediate = .{ .reg = 1, .value = value } });
        try scheduler.run(&cpu, 1);
        try std.testing.expectEqual(value, cpu.regs[1]);
        cpu.pc = 256;
        ext.pm[256] = 0x146c00080000;
        try std.testing.expectError(error.UnsupportedInstruction, scheduler.run(&cpu, 1));
    }
    try std.testing.expectEqual(4, cpu.cycles);
}

test "dual processor mailbox, shared memory and scheduling" {
    var local: [2][256]u32 = @splat(@splat(0));
    var cpus = [_]Cpu{ .{ .dm = &local[0], .cycles = 4 }, .{ .dm = &local[1], .cycles = 3 } };
    var shared: [4]u32 = @splat(0);
    const system: Multiprocessor = .{ .processors = &cpus, .shared = &shared, .base = 0x20000 };
    _ = try system.access(0x20a, 7);
    try std.testing.expectEqual(7, cpus[1].dm[10]);
    _ = try system.access(0x20003, 42);
    try std.testing.expectEqual(42, (try system.access(0x20003, null)).?);
    try std.testing.expectEqual(null, try system.access(0x20004, null));
    try std.testing.expectEqual(1, nextProcessor(&cpus).?);
    cpus[1].idle = true;
    try std.testing.expectEqual(0, nextProcessor(&cpus).?);
}
