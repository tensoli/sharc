const std = @import("std");
const elf = std.elf;
const Elf = elf.Elf32;
const Object = @This();
const Bytes = std.ArrayList(u8);
const Allocator = std.mem.Allocator;

const Section = enum(u16) {
    null,
    text,
    rodata,
    data,
    bss,
    @"rela.text",
    symtab,
    strtab,
    shstrtab,
};

const Relocation = @import("format.zig").Relocation;
pub const Code = @import("format.zig").Code;
pub const Location = struct { code: Code, pc: usize };
const Part = struct {
    bytes: Bytes = .empty,
    relocations: Bytes = .empty,
    index: u16 = 0,
};

arena: Allocator,
strings: Bytes = .empty,
symbols: Bytes = .empty,
parts: std.EnumArray(Code, Part) = .initFill(.{}),
extra: std.ArrayList(Code) = .empty,
constants: Bytes = .empty,
initialized: Bytes = .empty,
zeros: u32 = 0,
noinit: u32 = 0,
first_global: u32 = 0,

pub fn init(arena: Allocator) !Object {
    var obj: Object = .{ .arena = arena };
    obj.parts.getPtr(.text).index = @backingInt(Section.text);
    try obj.strings.append(arena, 0);
    try obj.symbols.appendNTimes(arena, 0, @sizeOf(Elf.Sym));
    return obj;
}

fn append(arena: Allocator, bytes: *Bytes, value: anytype) !void {
    var copy = value;
    if (@import("builtin").cpu.arch.endian() == .big) std.mem.byteSwap(@TypeOf(copy), &copy);
    try bytes.appendSlice(arena, std.mem.asBytes(&copy));
}

fn string(arena: Allocator, table: *Bytes, name: []const u8) !u32 {
    if (name.len == 0) return 0;
    const offset: u32 = @intCast(table.items.len);
    try table.appendSlice(arena, name);
    try table.append(arena, 0);
    return offset;
}

pub fn symbolCount(obj: *const Object) u32 {
    return @intCast(obj.symbols.items.len / @sizeOf(Elf.Sym));
}

pub fn addCode(obj: *Object, code: Code, bytes: []const u8) !Location {
    const part = obj.parts.getPtr(code);
    if (part.index == 0) {
        part.index = @intCast(@backingInt(Section.shstrtab) + 1 + obj.extra.items.len * 2);
        try obj.extra.append(obj.arena, code);
    }
    const location: Location = .{ .code = code, .pc = @divExact(part.bytes.items.len, 6) };
    try part.bytes.appendSlice(obj.arena, bytes);
    return location;
}

pub fn function(obj: *Object, name: []const u8, location: ?Location, words: usize, bind: elf.STB) !u24 {
    const index: u24 = @intCast(obj.symbolCount());
    try append(obj.arena, &obj.symbols, Elf.Sym{
        .name = try string(obj.arena, &obj.strings, name),
        .value = if (location) |loc| @intCast(loc.pc * 6) else 0,
        .size = @intCast(words * 6),
        .info = .{ .type = .FUNC, .bind = bind },
        .other = .{ .visibility = .DEFAULT },
        .shndx = if (location) |loc| obj.parts.get(loc.code).index else 0,
    });
    return index;
}

pub fn data(obj: *Object, name: []const u8, bytes: []const u8, immutable: bool, uninitialized: bool) !void {
    if (uninitialized) {
        try append(obj.arena, &obj.symbols, Elf.Sym{
            .name = try string(obj.arena, &obj.strings, name),
            .value = obj.noinit,
            .size = @intCast(bytes.len),
            .info = .{ .type = .OBJECT, .bind = .LOCAL },
            .other = .{ .visibility = .DEFAULT },
            .shndx = @intCast(@backingInt(Section.shstrtab) + 1 + obj.extra.items.len * 2),
        });
        obj.noinit += @intCast(bytes.len);
        return;
    }
    const section: Section = if (immutable) .rodata else if (std.mem.allEqual(u8, bytes, 0)) .bss else .data;
    const offset: u32 = if (section == .bss) blk: {
        const start = obj.zeros;
        obj.zeros += @intCast(bytes.len);
        break :blk start;
    } else blk: {
        const dest = if (immutable) &obj.constants else &obj.initialized;
        const start = dest.items.len;
        try dest.appendSlice(obj.arena, bytes);
        break :blk @intCast(start);
    };
    try append(obj.arena, &obj.symbols, Elf.Sym{
        .name = try string(obj.arena, &obj.strings, name),
        .value = offset,
        .size = @intCast(bytes.len),
        .info = .{ .type = .OBJECT, .bind = .LOCAL },
        .other = .{ .visibility = .DEFAULT },
        .shndx = @backingInt(section),
    });
}

pub fn relocate(obj: *Object, loc: Location, site: usize, symbol: u24, kind: Relocation, addend: i32) !void {
    try append(obj.arena, &obj.parts.getPtr(loc.code).relocations, Elf.Rela{
        .offset = @intCast((loc.pc + site) * 6),
        .info = .{ .sym = symbol, .type = @backingInt(kind) },
        .addend = addend,
    });
}

const Contents = struct {
    section: Section = .null,
    kind: elf.SHT,
    bytes: []const u8,
    flags: elf.SHF = .{},
    alignment: u32 = 4,
    link: Section = .null,
    info: u32 = 0,
    stride: u32 = 0,
};

pub fn finish(obj: *Object) ![]const u8 {
    const arena = obj.arena;
    var names: Bytes = .empty;
    try names.append(arena, 0);
    const section_names = @typeInfo(Section).@"enum".field_names;
    var name_offsets: [section_names.len + 7]u32 = undefined;
    inline for (section_names[1..], 1..) |name, i|
        name_offsets[i] = try string(arena, &names, "." ++ name);
    const writable: elf.SHF = .{ .ALLOC = true, .WRITE = true };
    const base = [_]Contents{
        .{ .section = .text, .kind = .PROGBITS, .bytes = obj.parts.get(.text).bytes.items, .flags = .{ .ALLOC = true, .EXECINSTR = true }, .alignment = 2 },
        .{ .section = .rodata, .kind = .PROGBITS, .bytes = obj.constants.items, .flags = .{ .ALLOC = true } },
        .{ .section = .data, .kind = .PROGBITS, .bytes = obj.initialized.items, .flags = writable },
        .{ .section = .bss, .kind = .NOBITS, .bytes = &.{}, .flags = writable },
        .{ .section = .@"rela.text", .kind = .RELA, .bytes = obj.parts.get(.text).relocations.items, .link = .symtab, .info = @backingInt(Section.text), .stride = @sizeOf(Elf.Rela), .flags = .{ .INFO_LINK = true } },
        .{ .section = .symtab, .kind = .SYMTAB, .bytes = obj.symbols.items, .link = .strtab, .info = obj.first_global, .stride = @sizeOf(Elf.Sym) },
        .{ .section = .strtab, .kind = .STRTAB, .bytes = obj.strings.items, .alignment = 1 },
        .{ .section = .shstrtab, .kind = .STRTAB, .bytes = names.items, .alignment = 1 },
    };
    var storage: [base.len + 7]Contents = undefined;
    @memcpy(storage[0..base.len], &base);
    for (obj.extra.items) |code| {
        const part = obj.parts.get(code);
        const i = part.index;
        name_offsets[i] = try string(arena, &names, try std.fmt.allocPrint(arena, ".{s}", .{@tagName(code)}));
        name_offsets[i + 1] = try string(arena, &names, try std.fmt.allocPrint(arena, ".rela.{s}", .{@tagName(code)}));
        storage[i - 1] = .{ .kind = .PROGBITS, .bytes = part.bytes.items, .flags = .{ .ALLOC = true, .EXECINSTR = true }, .alignment = 2 };
        storage[i] = .{ .kind = .RELA, .bytes = part.relocations.items, .link = .symtab, .info = i, .stride = @sizeOf(Elf.Rela), .flags = .{ .INFO_LINK = true } };
    }
    var count = base.len + obj.extra.items.len * 2;
    if (obj.noinit != 0) {
        name_offsets[count + 1] = try string(arena, &names, ".noinit");
        storage[count] = .{ .kind = .NOBITS, .bytes = &.{}, .flags = writable };
        count += 1;
    }
    storage[@backingInt(Section.shstrtab) - 1].bytes = names.items;
    const contents = storage[0..count];
    var out: Bytes = .empty;
    try append(arena, &out, Elf.Ehdr{
        .ident = .{ .class = .@"32", .data = .@"2LSB", .version = 1, .osabi = .NONE, .abiversion = 0 },
        .type = .REL,
        .machine = .SHARC,
        .version = 1,
        .entry = 0,
        .phoff = 0,
        .shoff = @sizeOf(Elf.Ehdr),
        .flags = .{ .int = 0 },
        .ehsize = @sizeOf(Elf.Ehdr),
        .phentsize = 0,
        .phnum = 0,
        .shentsize = @sizeOf(Elf.Shdr),
        .shnum = @intCast(contents.len + 1),
        .shstrndx = @backingInt(Section.shstrtab),
    });
    try out.appendNTimes(arena, 0, @sizeOf(Elf.Shdr));
    var offset: u32 = @intCast(@sizeOf(Elf.Ehdr) + (contents.len + 1) * @sizeOf(Elf.Shdr));
    for (contents, 1..) |item, index| {
        std.debug.assert(item.section == .null or index == @backingInt(item.section));
        offset = try std.math.add(u32, offset, -%offset & (item.alignment - 1));
        const len = std.math.cast(u32, item.bytes.len) orelse return error.Overflow;
        try append(arena, &out, Elf.Shdr{
            .name = name_offsets[index],
            .type = item.kind,
            .flags = .{ .shf = item.flags },
            .addr = 0,
            .offset = offset,
            .size = if (item.kind != .NOBITS) len else if (item.section == .bss) obj.zeros else obj.noinit,
            .link = @backingInt(item.link),
            .info = item.info,
            .addralign = item.alignment,
            .entsize = item.stride,
        });
        offset = try std.math.add(u32, offset, len);
    }
    try out.ensureTotalCapacityPrecise(arena, offset);
    for (contents) |item| {
        try out.appendNTimes(arena, 0, -%out.items.len & (item.alignment - 1));
        out.appendSliceAssumeCapacity(item.bytes);
    }
    return out.items;
}
