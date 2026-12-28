const std = @import("std");
const linker = @import("linker.zig");
const executable = @import("elf/executable.zig");
const Cpu = @import("emulator/cpu.zig").Cpu;
const caller = @embedFile("caller.o");
const callee = @embedFile("callee.o");
const layout: linker.Layout = .{ .pm_base = 0x8100, .dm_base = 0xc000, .entry = "_start_dsp1" };
const equal = std.testing.expectEqual;
const expectError = std.testing.expectError;

fn read(comptime T: type, bytes: []const u8, offset: usize) T {
    var value = std.mem.bytesToValue(T, bytes[offset..][0..@sizeOf(T)]);
    if (@import("builtin").cpu.arch.endian() == .big) std.mem.byteSwap(T, &value);
    return value;
}

test "two object files execute from the linked ELF entry in either order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{ .{ caller, callee }, .{ callee, caller } }, 0..) |inputs, order| {
        const image = try linker.link(a, &inputs, layout);
        const file = try executable.encode(a, image);
        const Elf = std.elf.Elf32;
        const header = read(Elf.Ehdr, file, 0);
        try equal(.EXEC, header.type);
        try equal(.SHARC, header.machine);
        try equal(2, header.phnum);
        try equal(6 * (@as(u32, layout.pm_base) + image.exports.get(layout.entry).?), header.entry);
        const code = read(Elf.Phdr, file, header.phoff);
        const data = read(Elf.Phdr, file, header.phoff + header.phentsize);
        try equal(layout.pm_base * 6, code.vaddr);
        try equal(layout.dm_base * 4, data.vaddr);
        try equal(16, data.filesz);
        try std.testing.expectEqualSlices(u8, image.code, file[code.offset..][0..code.filesz]);
        try std.testing.expectEqualSlices(u8, image.data, file[data.offset..][0..data.filesz]);
        const pm = try a.alloc(u48, code.vaddr / 6 + code.filesz / 6);
        const dm = try a.alloc(u32, 0xd000);
        for (pm[code.vaddr / 6 ..], 0..) |*word, i| word.* = std.mem.readInt(u48, file[code.offset + i * 6 ..][0..6], .little);
        for (0..data.filesz / 4) |i| dm[data.vaddr / 4 + i] = read(u32, file, data.offset + i * 4);
        const samples = layout.dm_base + order;
        try equal(0, dm[samples + 2]);
        dm[samples] = 1;
        pm[0] = 0x06be00000000 | @as(u48, header.entry / 6);
        pm[1] = 0x008000000000;
        var cpu: Cpu = .{ .dm = dm };
        cpu.regs[0x17] = 0xcfff;
        try cpu.run(pm, 256);
        try equal(42, dm[samples + 2]);
        try equal(0xcfff, cpu.regs[0x17]);
        try equal(0, cpu.depth);
    }
}

test "invalid placement, missing and duplicate definitions are rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectError(error.UnknownEntry, linker.link(a, &.{callee}, layout));
    try expectError(error.UndefinedSymbol, linker.link(a, &.{caller}, layout));
    try expectError(error.DuplicateExport, linker.link(a, &.{ caller, callee, callee }, layout));
    var invalid = layout;
    invalid.pm_base = 0xffffff;
    try expectError(error.ProgramTooLarge, linker.link(a, &.{ caller, callee }, invalid));
    invalid = layout;
    invalid.dm_base = 0x3fffffff;
    try expectError(error.DataAddressOverflow, linker.link(a, &.{ caller, callee }, invalid));
    try expectError(error.TruncatedElf, linker.link(a, &.{caller[0 .. caller.len - 1]}, layout));
}

test "reject invalid relocation sites, symbol indices and field types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Elf = std.elf.Elf32;
    const header = read(Elf.Ehdr, caller, 0);
    const rel = for (0..header.shnum) |i| {
        const sh = read(Elf.Shdr, caller, header.shoff + i * header.shentsize);
        if (sh.type == .RELA) break sh;
    } else return error.MissingRelocations;
    var damaged = caller.*;
    const inputs = [_][]const u8{ &damaged, callee };
    const record = damaged[rel.offset..][0..@sizeOf(Elf.Rela)];
    std.mem.writeInt(u32, record[0..4], 1, .little);
    try expectError(error.InvalidRelocation, linker.link(a, &inputs, layout));
    damaged = caller.*;
    @memset(record[5..8], 0);
    try expectError(error.InvalidRelocation, linker.link(a, &inputs, layout));
    damaged = caller.*;
    record[4] = 255;
    try expectError(error.UnsupportedRelocation, linker.link(a, &inputs, layout));
    damaged = caller.*;
    @memcpy(damaged[rel.offset + rel.entsize ..][0..4], record[0..4]);
    try expectError(error.DuplicateRelocation, linker.link(a, &inputs, layout));
}
