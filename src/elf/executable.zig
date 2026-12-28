const std = @import("std");
const Elf = std.elf.Elf32;
const Image = @import("../linker.zig").Image;
const Bytes = std.ArrayList(u8);
const Allocator = std.mem.Allocator;
const names = "\x00.text\x00.data\x00.symtab\x00.strtab\x00.shstrtab\x00.vectors\x00.internal\x00.noinit\x00";

fn append(arena: Allocator, out: *Bytes, value: anytype) !void {
    var copy = value;
    if (@import("builtin").cpu.arch.endian() == .big) std.mem.byteSwap(@TypeOf(copy), &copy);
    try out.appendSlice(arena, std.mem.asBytes(&copy));
}

fn segment(arena: Allocator, out: *Bytes, offset: u32, address: u32, size: u32, code: bool) !void {
    try append(arena, out, Elf.Phdr{
        .type = .LOAD,
        .offset = offset,
        .vaddr = address,
        .paddr = address,
        .filesz = size,
        .memsz = size,
        .flags = .{ .R = true, .W = !code, .X = code },
        .@"align" = if (code) 2 else 4,
    });
}

fn section(comptime name: []const u8, kind: std.elf.SHT, offset: u32, size: u32) Elf.Shdr {
    return .{
        .name = comptime std.mem.indexOf(u8, names, name ++ "\x00").?,
        .type = kind,
        .flags = .{ .shf = .{} },
        .addr = 0,
        .offset = offset,
        .size = size,
        .link = 0,
        .info = 0,
        .addralign = if (kind == .STRTAB) 1 else 4,
        .entsize = 0,
    };
}

pub fn encode(arena: Allocator, image: Image) ![]const u8 {
    return encodeWithBootPage(arena, image, null);
}

pub fn encodeWithBootPage(arena: Allocator, image: Image, page: ?*const [256]u48) ![]const u8 {
    const pm = @as(u32, image.layout.pm_base) * 6;
    const dm = @as(u32, image.layout.dm_base) * 4;
    const internal_size = @as(u32, image.internal_count) * 6;
    const extra: u16 = @intFromBool(internal_size != 0);
    const segments: u16 = 1 + extra + @as(u16, @intFromBool(image.data.len != 0)) + @intFromBool(page != null);
    const noinit_index: u16 = 6 + extra + @as(u16, @intFromBool(page != null));
    const sections = noinit_index + @as(u16, @intFromBool(image.noinit_size != 0));
    const page_offset = @sizeOf(Elf.Ehdr) + @as(u32, segments) * @sizeOf(Elf.Phdr);
    const page_size: u32 = if (page == null) 0 else 256 * 6;
    const internal_offset = page_offset + page_size;
    const text_offset = internal_offset + internal_size;
    const text_size: u32 = @intCast(image.code.len - internal_size);
    const data_offset = std.mem.alignForward(u32, text_offset + text_size, 4);
    const data_size: u32 = @intCast(image.data.len);
    const sym_offset = try std.math.add(u32, data_offset, data_size);
    var strings: Bytes = .empty;
    try strings.append(arena, 0);
    var symbols: Bytes = .empty;
    try symbols.appendNTimes(arena, 0, @sizeOf(Elf.Sym));
    var first_global: u32 = 1;
    for ([_]bool{ false, true }) |global| {
        for (image.symbols) |sym| {
            if (sym.global != global) continue;
            if (!global) first_global += 1;
            const name = std.math.cast(u32, strings.items.len) orelse return error.Overflow;
            try strings.appendSlice(arena, sym.name);
            try strings.append(arena, 0);
            try append(arena, &symbols, Elf.Sym{
                .name = name,
                .value = if (sym.function) image.address(sym.offset / 6) * 6 else dm + sym.offset,
                .size = sym.size,
                .info = .{ .type = if (sym.function) .FUNC else .OBJECT, .bind = if (global) .GLOBAL else .LOCAL },
                .other = .{ .visibility = .DEFAULT },
                .shndx = if (!sym.function) (if (sym.offset >= data_size) noinit_index else 2) else if (sym.offset < internal_size) noinit_index - 1 else 1,
            });
        }
    }
    const symsize = std.math.cast(u32, symbols.items.len) orelse return error.Overflow;
    const strsize = std.math.cast(u32, strings.items.len) orelse return error.Overflow;
    const str_offset = try std.math.add(u32, sym_offset, symsize);
    const names_offset = try std.math.add(u32, str_offset, strsize);
    const shoff = std.mem.alignForward(u64, @as(u64, names_offset) + names.len, 4);
    const size = std.math.cast(u32, shoff + @as(u32, sections) * @sizeOf(Elf.Shdr)) orelse return error.Overflow;
    var out = try Bytes.initCapacity(arena, size);
    try append(arena, &out, Elf.Ehdr{
        .ident = .{ .class = .@"32", .data = .@"2LSB", .version = 1, .osabi = .NONE, .abiversion = 0 },
        .type = .EXEC,
        .machine = .SHARC,
        .version = 1,
        .entry = if (page != null) 0x8005 * 6 else image.address(image.entry) * 6,
        .phoff = @sizeOf(Elf.Ehdr),
        .shoff = @intCast(shoff),
        .flags = .{ .int = 0 },
        .ehsize = @sizeOf(Elf.Ehdr),
        .phentsize = @sizeOf(Elf.Phdr),
        .phnum = segments,
        .shentsize = @sizeOf(Elf.Shdr),
        .shnum = sections,
        .shstrndx = 5,
    });
    if (page != null) try segment(arena, &out, page_offset, 0x8000 * 6, page_size, true);
    if (internal_size != 0) try segment(arena, &out, internal_offset, @as(u32, image.layout.internal_base) * 6, internal_size, true);
    try segment(arena, &out, text_offset, pm, text_size, true);
    if (data_size != 0) try segment(arena, &out, data_offset, dm, data_size, false);
    if (page) |words| {
        for (words) |word| std.mem.writeInt(u48, try out.addManyAsArray(arena, 6), word, .little);
    }
    try out.appendSlice(arena, image.code);
    try out.appendNTimes(arena, 0, data_offset - out.items.len);
    try out.appendSlice(arena, image.data);
    try out.appendSlice(arena, symbols.items);
    try out.appendSlice(arena, strings.items);
    try out.appendSlice(arena, names);
    try out.appendNTimes(arena, 0, @as(usize, @intCast(shoff)) - out.items.len + @sizeOf(Elf.Shdr));
    var text = section(".text", .PROGBITS, text_offset, text_size);
    text.flags.shf = .{ .EXECINSTR = true, .ALLOC = true };
    text.addr = pm;
    text.addralign = 2;
    try append(arena, &out, text);
    var data = section(".data", .PROGBITS, data_offset, data_size);
    data.flags.shf = .{ .WRITE = true, .ALLOC = true };
    data.addr = dm;
    try append(arena, &out, data);
    var symtab = section(".symtab", .SYMTAB, sym_offset, symsize);
    symtab.link = 4;
    symtab.info = first_global;
    symtab.entsize = @sizeOf(Elf.Sym);
    try append(arena, &out, symtab);
    try append(arena, &out, section(".strtab", .STRTAB, str_offset, strsize));
    try append(arena, &out, section(".shstrtab", .STRTAB, names_offset, names.len));
    if (page != null) {
        var vectors = section(".vectors", .PROGBITS, page_offset, page_size);
        vectors.flags.shf = text.flags.shf;
        vectors.addr = 0x8000 * 6;
        vectors.addralign = 2;
        try append(arena, &out, vectors);
    }
    if (internal_size != 0) {
        var internal = section(".internal", .PROGBITS, internal_offset, internal_size);
        internal.flags.shf = text.flags.shf;
        internal.addr = @as(u32, image.layout.internal_base) * 6;
        internal.addralign = 2;
        try append(arena, &out, internal);
    }
    if (image.noinit_size != 0) {
        var noinit = section(".noinit", .NOBITS, sym_offset, image.noinit_size);
        noinit.flags.shf = data.flags.shf;
        noinit.addr = dm + data_size;
        try append(arena, &out, noinit);
    }
    std.debug.assert(out.items.len == size);
    return out.items;
}
