const std = @import("std");
const Elf = std.elf.Elf32;

const Segment = @import("../listing.zig").Segment;

fn read(comptime T: type, bytes: []const u8, offset: usize) !T {
    if (offset > bytes.len or bytes.len - offset < @sizeOf(T)) return error.TruncatedElf;
    var value = std.mem.bytesToValue(T, bytes[offset..][0..@sizeOf(T)]);
    if (@import("builtin").cpu.arch.endian() == .big) std.mem.byteSwap(T, &value);
    return value;
}

pub fn segments(arena: std.mem.Allocator, bytes: []const u8) ![]const Segment {
    if (!std.mem.startsWith(u8, bytes, "\x7fELF\x01\x01\x01")) return error.InvalidElf;
    const header = try read(Elf.Ehdr, bytes, 0);
    if (header.type != .EXEC or header.machine != .SHARC or header.version != 1 or
        header.ehsize != @sizeOf(Elf.Ehdr) or header.phentsize != @sizeOf(Elf.Phdr)) return error.InvalidElf;
    const size = @sizeOf(Elf.Phdr);
    if (header.phoff > bytes.len or header.phnum > (bytes.len - header.phoff) / size) return error.TruncatedElf;
    var result: std.ArrayList(Segment) = .empty;
    for (0..header.phnum) |i| {
        const ph = try read(Elf.Phdr, bytes, header.phoff + i * size);
        if (ph.type != .LOAD or !ph.flags.X or ph.filesz == 0) continue;
        if (ph.vaddr % 6 != 0 or ph.filesz % 6 != 0 or ph.filesz > ph.memsz or
            @as(u64, ph.vaddr) + ph.memsz > 6 * 0x1000000) return error.InvalidProgramSegment;
        if (ph.offset > bytes.len or ph.filesz > bytes.len - ph.offset) return error.TruncatedElf;
        try result.append(arena, .{ .base = ph.vaddr / 6, .code = bytes[ph.offset..][0..ph.filesz] });
    }
    return Segment.ordered(result.items);
}

pub fn loadData(bytes: []const u8, dm: []u32) !u24 {
    const header = try read(Elf.Ehdr, bytes, 0);
    if (header.entry % 6 != 0 or header.entry / 6 > 0xffffff) return error.InvalidEntry;
    for (0..header.phnum) |i| {
        const ph = try read(Elf.Phdr, bytes, header.phoff + i * @sizeOf(Elf.Phdr));
        if (ph.type != .LOAD or ph.flags.X) continue;
        if (ph.vaddr % 4 != 0 or ph.memsz % 4 != 0 or ph.filesz > ph.memsz or
            @as(u64, ph.vaddr) + ph.memsz > dm.len * 4) return error.DataBounds;
        if (ph.offset > bytes.len or ph.filesz > bytes.len - ph.offset) return error.TruncatedElf;
        const dest = dm[ph.vaddr / 4 ..][0 .. ph.memsz / 4];
        @memset(dest, 0);
        @memcpy(std.mem.sliceAsBytes(dest)[0..ph.filesz], bytes[ph.offset..][0..ph.filesz]);
        if (@import("builtin").cpu.arch.endian() == .big) for (dest) |*v| {
            v.* = @byteSwap(v.*);
        };
    }
    return @intCast(header.entry / 6);
}

fn contents(bytes: []const u8, section: Elf.Shdr) ![]const u8 {
    if (section.offset > bytes.len or section.size > bytes.len - section.offset) return error.TruncatedElf;
    return bytes[section.offset..][0..section.size];
}

pub fn symbols(bytes: []const u8, listing: *@import("../listing.zig").Index) !void {
    const h = try read(Elf.Ehdr, bytes, 0);
    if (h.shnum == 0) return;
    const stride = @sizeOf(Elf.Shdr);
    if (h.shentsize != stride or h.shoff > bytes.len or h.shnum > (bytes.len - h.shoff) / stride) return error.InvalidSectionTable;
    for (0..h.shnum) |i| {
        const table = try read(Elf.Shdr, bytes, h.shoff + i * stride);
        if (table.type != .SYMTAB) continue;
        if (table.link >= h.shnum or table.entsize != @sizeOf(Elf.Sym) or table.size % @sizeOf(Elf.Sym) != 0) return error.InvalidSymbols;
        const strings = try read(Elf.Shdr, bytes, h.shoff + table.link * stride);
        if (strings.type != .STRTAB) return error.InvalidSymbols;
        const names = try contents(bytes, strings);
        const data = try contents(bytes, table);
        for (0..data.len / @sizeOf(Elf.Sym)) |j| {
            const sym = try read(Elf.Sym, data, j * @sizeOf(Elf.Sym));
            if (sym.shndx == 0 or sym.shndx >= h.shnum or sym.name == 0) continue;
            if (sym.info.type != .FUNC and sym.info.type != .OBJECT) continue;
            if (sym.name >= names.len) return error.InvalidSymbols;
            const tail = names[sym.name..];
            const name = tail[0 .. std.mem.indexOfScalar(u8, tail, 0) orelse return error.InvalidSymbols];
            for (name) |c| if (c < 32 or c == 127) return error.InvalidSymbols;
            const unit: u32 = if (sym.info.type == .FUNC) 6 else 4;
            if (sym.value % unit != 0) return error.InvalidSymbols;
            const map = if (sym.info.type == .FUNC) &listing.names else &listing.data;
            try map.put(listing.arena, sym.value / unit, name);
        }
    }
}

test "read split code in address order, skip data and reject invalid segments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const code: [12]u8 = @splat(0);
    const bytes = try @import("executable.zig").encode(alloc, .{
        .layout = .{ .pm_base = 0x40000, .dm_base = 0xc000, .entry = "main" },
        .internal_count = 1,
        .entry = 0,
        .code = &code,
        .data = "data",
        .symbols = &.{},
        .exports = .empty,
    });
    const result = try segments(alloc, bytes);
    try std.testing.expectEqual(2, result.len);
    try std.testing.expectEqual(0x8100, result[0].base);
    try std.testing.expectEqual(0x40000, result[1].base);
    try std.testing.expectError(error.TruncatedElf, segments(alloc, bytes[0..@sizeOf(Elf.Ehdr)]));
    const copy = try alloc.dupe(u8, bytes);
    const addr = @sizeOf(Elf.Ehdr) + @offsetOf(Elf.Phdr, "vaddr");
    std.mem.writeInt(u32, copy[addr..][0..4], 1, .little);
    try std.testing.expectError(error.InvalidProgramSegment, segments(alloc, copy));
    std.mem.writeInt(u32, copy[addr..][0..4], 0x40000 * 6, .little);
    try std.testing.expectError(error.OverlappingProgramSegments, segments(alloc, copy));
}
