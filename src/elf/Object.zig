const std = @import("std");
const Elf = std.elf.Elf32;
const Object = @This();

text: []const u8,
symbols: []const Symbol,
relocations: []const Elf.Rela,

pub fn dataSize(obj: Object) struct { initialized: u64, noinit: u64 } {
    var initialized: u64 = 0;
    var noinit: u64 = 0;
    for (obj.symbols) |sym| switch (sym.value) {
        .initialized => |bytes| initialized += bytes.len,
        .zeros => |size| initialized += size,
        .noinit => |size| noinit += size,
        else => {},
    };
    return .{ .initialized = initialized, .noinit = noinit };
}

pub const Symbol = struct {
    name: []const u8,
    global: bool,
    value: union(enum) {
        external,
        function: struct { offset: u32, size: u32, section: Code = .text },
        initialized: []const u8,
        zeros: u32,
        noinit: u32,
    },
};

fn range(bytes: []const u8, offset: usize, size: usize) ![]const u8 {
    if (offset > bytes.len or size > bytes.len - offset) return error.TruncatedElf;
    return bytes[offset..][0..size];
}

fn read(comptime T: type, bytes: []const u8, offset: usize) !T {
    var value = std.mem.bytesToValue(T, try range(bytes, offset, @sizeOf(T)));
    if (@import("builtin").cpu.arch.endian() == .big) std.mem.byteSwap(T, &value);
    return value;
}

fn string(table: []const u8, offset: u32) ![]const u8 {
    if (offset >= table.len) return error.InvalidString;
    const tail = table[offset..];
    return tail[0 .. std.mem.indexOfScalar(u8, tail, 0) orelse return error.InvalidString];
}

pub const Code = @import("format.zig").Code;
const Section = enum {
    text,
    internal,
    @"vectors.sport1",
    @"vectors.irq2",
    @"rela.text",
    @"rela.internal",
    @"rela.vectors.sport1",
    @"rela.vectors.irq2",
    data,
    rodata,
    bss,
    noinit,
    symtab,
    strtab,
    shstrtab,
};
const Sections = std.EnumArray(Section, u16);
const Offsets = std.EnumArray(Code, u32);
const code_names = @typeInfo(Code).@"enum".field_names;

fn sectionKind(name: []const u8) !Section {
    if (name.len < 2 or name[0] != '.') return error.UnsupportedSection;
    return std.meta.stringToEnum(Section, name[1..]) orelse error.UnsupportedSection;
}

fn symbol(sym: Elf.Sym, names: []const u8, sections: Sections, headers: []const Elf.Shdr, bytes: []const u8, offsets: Offsets) !Symbol {
    const name = try string(names, sym.name);
    const global = switch (sym.info.bind) {
        .LOCAL => false,
        .GLOBAL => true,
        else => return error.UnsupportedBinding,
    };
    if (global and (name.len == 0 or !std.unicode.utf8ValidateSlice(name))) return error.InvalidSymbolName;
    var result: Symbol = .{ .name = name, .global = global, .value = .external };
    if (sym.shndx == 0) {
        if (!global or sym.info.type != .FUNC or sym.value != 0 or sym.size != 0) return error.InvalidImport;
        return result;
    }
    if (sym.shndx >= headers.len) return error.InvalidSymbolSection;
    const sh = headers[sym.shndx];
    if (sym.size == 0 or sym.value > sh.size or sym.size > sh.size - sym.value) return error.InvalidSymbolRange;
    if (sym.info.type == .FUNC) {
        if (sym.value % 6 != 0 or sym.size % 6 != 0) return error.InvalidFunction;
        inline for (code_names) |key| {
            if (sym.shndx == sections.get(@field(Section, key))) {
                const code = @field(Code, key);
                result.value = .{ .function = .{ .offset = offsets.get(code) + sym.value, .size = sym.size, .section = code } };
                return result;
            }
        }
        return error.InvalidSymbolSection;
    } else {
        if (global or sym.info.type != .OBJECT or sym.value % 4 != 0 or sym.size % 4 != 0) return error.InvalidDataSymbol;
        if (sym.shndx == sections.get(.noinit)) {
            result.value = .{ .noinit = sym.size };
        } else if (sym.shndx == sections.get(.bss)) {
            result.value = .{ .zeros = sym.size };
        } else if (sym.shndx == sections.get(.data) or sym.shndx == sections.get(.rodata)) {
            result.value = .{ .initialized = try range(bytes, @as(usize, sh.offset) + sym.value, sym.size) };
        } else return error.InvalidSymbolSection;
    }
    return result;
}

pub fn parse(arena: std.mem.Allocator, bytes: []const u8) !Object {
    const h = try read(Elf.Ehdr, bytes, 0);
    if (!std.mem.eql(u8, &h.ident.magic, std.elf.MAGIC) or h.ident.class != .@"32" or
        h.ident.data != .@"2LSB" or h.ident.version != 1 or h.version != 1 or
        h.type != .REL or h.machine != .SHARC or h.ehsize != @sizeOf(Elf.Ehdr) or
        h.phnum != 0 or h.shentsize != @sizeOf(Elf.Shdr)) return error.InvalidSharcObject;
    if (h.shnum == 0 or h.shstrndx >= h.shnum) return error.InvalidSectionTable;
    const table = try range(bytes, h.shoff, @as(usize, h.shnum) * h.shentsize);
    const headers = try arena.alloc(Elf.Shdr, h.shnum);
    for (headers, 0..) |*sh, i| sh.* = try read(Elf.Shdr, table, i * h.shentsize);
    const strings = headers[h.shstrndx];
    const names = try range(bytes, strings.offset, strings.size);
    var sections = Sections.initFill(0);
    for (headers[1..], 1..) |sh, i| {
        const kind = try sectionKind(try string(names, sh.name));
        if (sections.get(kind) != 0) return error.DuplicateSection;
        sections.set(kind, @intCast(i));
        const expected: std.elf.SHT = switch (kind) {
            .text, .internal, .@"vectors.sport1", .@"vectors.irq2", .data, .rodata => .PROGBITS,
            .bss, .noinit => .NOBITS,
            .symtab => .SYMTAB,
            .strtab, .shstrtab => .STRTAB,
            .@"rela.text", .@"rela.internal", .@"rela.vectors.sport1", .@"rela.vectors.irq2" => .RELA,
        };
        if (sh.type != expected) return error.InvalidSectionType;
        if (sh.type != .NOBITS) _ = try range(bytes, sh.offset, sh.size);
    }
    if (sections.get(.text) == 0 or sections.get(.symtab) == 0 or sections.get(.strtab) == 0 or
        sections.get(.shstrtab) != h.shstrndx) return error.MissingSection;
    var code: std.ArrayList(u8) = .empty;
    var offsets = Offsets.initFill(0);
    var relocations: std.ArrayList(Elf.Rela) = .empty;
    var sites: std.AutoHashMapUnmanaged(u32, void) = .empty;
    inline for (code_names) |key| {
        const index = sections.get(@field(Section, key));
        const rel_index = sections.get(@field(Section, "rela." ++ key));
        if (index != 0) {
            const sh = headers[index];
            if (!sh.flags.shf.EXECINSTR or sh.size % 6 != 0 or sh.size / 6 > (1 << 24) - code.items.len / 6)
                return error.InvalidText;
            const base: u32 = @intCast(code.items.len);
            offsets.set(@field(Code, key), base);
            try code.appendSlice(arena, try range(bytes, sh.offset, sh.size));
            if (rel_index != 0) {
                const rel = headers[rel_index];
                if (rel.link != sections.get(.symtab) or rel.info != index or
                    rel.entsize != @sizeOf(Elf.Rela) or rel.size % rel.entsize != 0) return error.InvalidRelocationTable;
                const entries = try range(bytes, rel.offset, rel.size);
                for (0..rel.size / rel.entsize) |i| {
                    var r = try read(Elf.Rela, entries, i * rel.entsize);
                    if (r.offset >= sh.size or r.offset % 6 != 0 or r.info.sym == 0) return error.InvalidRelocation;
                    r.offset += base;
                    if ((try sites.getOrPut(arena, r.offset)).found_existing) return error.DuplicateRelocation;
                    try relocations.append(arena, r);
                }
            }
        } else if (rel_index != 0) return error.InvalidRelocationTable;
    }
    if (code.items.len == 0) return error.InvalidText;
    const symtab = headers[sections.get(.symtab)];
    const strtab = headers[sections.get(.strtab)];
    if (symtab.link != sections.get(.strtab) or symtab.entsize != @sizeOf(Elf.Sym) or
        symtab.size == 0 or symtab.size % symtab.entsize != 0) return error.InvalidSymbolTable;
    const strings_data = try range(bytes, strtab.offset, strtab.size);
    const records = try range(bytes, symtab.offset, symtab.size);
    const symbols = try arena.alloc(Symbol, symtab.size / symtab.entsize - 1);
    if (symtab.info == 0 or symtab.info > symbols.len + 1 or !std.mem.allEqual(u8, records[0..@sizeOf(Elf.Sym)], 0))
        return error.InvalidSymbolTable;
    var used = std.EnumArray(Section, u32).initFill(0);
    for (symbols, 1..) |*s, i| {
        const sym = try read(Elf.Sym, records, i * symtab.entsize);
        s.* = try symbol(sym, strings_data, sections, headers, bytes, offsets);
        if (s.global != (i >= symtab.info)) return error.InvalidSymbolBinding;
        if (s.value == .initialized or s.value == .zeros) {
            const kind = try sectionKind(try string(names, headers[sym.shndx].name));
            if (sym.value != used.get(kind)) return error.InvalidDataLayout;
            used.set(kind, sym.value + sym.size);
        }
    }
    for ([_]Section{ .data, .rodata, .bss }) |kind| {
        if (sections.get(kind) != 0 and used.get(kind) != headers[sections.get(kind)].size) return error.InvalidDataLayout;
    }
    for (relocations.items) |r| if (r.info.sym > symbols.len) return error.InvalidRelocation;
    return .{ .text = code.items, .symbols = symbols, .relocations = relocations.items };
}

test "truncated records and wrong machine identifiers fail before section access" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.TruncatedElf, parse(arena.allocator(), "ELF"));
    try std.testing.expectError(error.InvalidSharcObject, parse(arena.allocator(), &@as([52]u8, @splat(0))));
}
