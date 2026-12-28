const std = @import("std");
const Elf = std.elf.Elf32;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;

fn read(comptime T: type, bytes: []const u8, offset: usize) T {
    var value = std.mem.bytesToValue(T, bytes[offset..][0..@sizeOf(T)]);
    if (@import("builtin").cpu.arch.endian() == .big) std.mem.byteSwap(T, &value);
    return value;
}

const Object = struct {
    bytes: []const u8,
    header: Elf.Ehdr,

    fn open(bytes: []const u8) !Object {
        const h = read(Elf.Ehdr, bytes, 0);
        try std.testing.expectEqualStrings("\x7fELF", &h.ident.magic);
        try equal(.@"32", h.ident.class);
        try equal(.@"2LSB", h.ident.data);
        try equal(.REL, h.type);
        try equal(133, @backingInt(h.machine));
        try equal(0, h.entry);
        try equal(0, h.phnum);
        try equal(@sizeOf(Elf.Shdr), h.shentsize);
        return .{ .bytes = bytes, .header = h };
    }

    fn section(obj: Object, index: usize) Elf.Shdr {
        return read(Elf.Shdr, obj.bytes, obj.header.shoff + index * obj.header.shentsize);
    }

    fn payload(obj: Object, sh: Elf.Shdr) []const u8 {
        return obj.bytes[sh.offset..][0..sh.size];
    }

    fn find(obj: Object, name: []const u8) !Elf.Shdr {
        const names = obj.payload(obj.section(obj.header.shstrndx));
        for (1..obj.header.shnum) |index| {
            const sh = obj.section(index);
            if (std.mem.eql(u8, name, std.mem.sliceTo(names[sh.name..], 0))) return sh;
        }
        return error.MissingSection;
    }
};

test "section-relative calls and undefined workspace reservations" {
    const obj = try Object.open(@embedFile("sections.o"));
    const workspace = try obj.find(".noinit");
    try equal(.NOBITS, workspace.type);
    try equal(819202 * 4, workspace.size);
    try expect(obj.bytes.len < workspace.size);
    inline for (.{ ".vectors.sport1", ".internal" }, .{ ".internal", ".noinit" }, .{ 15, 12 }) |name, target, kind| {
        const rel = try obj.find(".rela" ++ name);
        const code = try obj.find(name);
        try equal(code.name, obj.section(rel.info).name);
        try equal(1, rel.size / rel.entsize);
        const r = read(Elf.Rela, obj.payload(rel), 0);
        try equal(kind, r.info.type);
        try expect(r.offset < code.size);
        const table = obj.section(rel.link);
        const sym = read(Elf.Sym, obj.payload(table), @as(usize, r.info.sym) * table.entsize);
        try equal((try obj.find(target)).name, obj.section(sym.shndx).name);
    }
}

test "ELF function symbols use byte offsets and code matches raw output" {
    const obj = try Object.open(@embedFile("api.o"));
    const text = try obj.find(".text");
    try expect(text.flags.shf.EXECINSTR and text.flags.shf.ALLOC);
    try std.testing.expectEqualSlices(u8, @embedFile("api.bin"), obj.payload(text));
    const table = try obj.find(".symtab");
    try equal(1, table.info);
    const names = obj.payload(obj.section(table.link));
    for ([_][]const u8{ "add", "reset" }, 1..) |name, i| {
        const sym = read(Elf.Sym, obj.payload(table), i * table.entsize);
        try std.testing.expectEqualStrings(name, std.mem.sliceTo(names[sym.name..], 0));
        try equal(.GLOBAL, sym.info.bind);
        try equal(.FUNC, sym.info.type);
        try equal((i - 1) * 12, sym.value);
        try equal((3 - i) * 6, sym.size);
    }
}

test "ELF aliases share the original function without moving it" {
    const obj = try Object.open(@embedFile("alias.o"));
    try std.testing.expectEqualSlices(u8, @embedFile("api.bin"), obj.payload(try obj.find(".text")));
    const table = try obj.find(".symtab");
    const symbols = obj.payload(table);
    try equal(12, read(Elf.Sym, symbols, table.entsize).value);
    try equal(12, read(Elf.Sym, symbols, 3 * table.entsize).value);
}

test "ELF keeps inline code and relocates calls in interrupt handlers" {
    const obj = try Object.open(@embedFile("transfer.o"));
    const raw = @embedFile("transfer.bin");
    const text = obj.payload(try obj.find(".text"));
    try equal(raw.len, text.len);
    const rel = try obj.find(".rela.text");
    try equal(1, rel.size / rel.entsize);
    const call = read(Elf.Rela, obj.payload(rel), 0);
    try equal(15, call.info.type);
    const table = obj.section(rel.link);
    const target = read(Elf.Sym, obj.payload(table), @as(usize, call.info.sym) * table.entsize);
    try equal(target.value, @as(i64, call.offset) + 6 * @as(i64, std.mem.readInt(i24, raw[call.offset..][0..3], .little)));
    try std.testing.expectEqualSlices(u8, raw[0..call.offset], text[0..call.offset]);
    try std.testing.expectEqualSlices(u8, raw[call.offset + 3 ..], text[call.offset + 3 ..]);
}

test "ELF call and data relocations reproduce raw instructions at the same base" {
    const obj = try Object.open(@embedFile("shared.o"));
    const raw = @embedFile("shared.bin");
    var code: [raw.len]u8 = undefined;
    @memcpy(&code, obj.payload(try obj.find(".text")));
    try std.testing.expectEqualSlices(u8, @embedFile("shared.bin.dm"), obj.payload(try obj.find(".data")));
    const rel = try obj.find(".rela.text");
    try equal(.RELA, rel.type);
    try equal(@sizeOf(Elf.Rela), rel.entsize);
    try expect(obj.section(rel.info).flags.shf.EXECINSTR);
    const table = obj.section(rel.link);
    try equal(.SYMTAB, table.type);
    var calls: usize = 0;
    var addresses: usize = 0;
    for (0..rel.size / rel.entsize) |i| {
        const r = read(Elf.Rela, obj.payload(rel), i * rel.entsize);
        const s = read(Elf.Sym, obj.payload(table), @as(usize, r.info.sym) * table.entsize);
        try equal(0, r.offset % 6);
        try equal(0, r.addend);
        switch (r.info.type) {
            12 => {
                try equal(.OBJECT, s.info.type);
                try equal(0, read(u32, &code, r.offset));
                std.mem.writeInt(u32, code[r.offset..][0..4], 4096 + s.value, .little);
                addresses += 1;
            },
            15 => {
                try equal(.FUNC, s.info.type);
                try equal(.LOCAL, s.info.bind);
                const delta = @as(i64, s.value) - r.offset;
                std.mem.writeInt(i24, code[r.offset..][0..3], @intCast(@divExact(delta, 6)), .little);
                calls += 1;
            },
            else => return error.UnexpectedRelocation,
        }
    }
    try equal(2, calls);
    try expect(addresses != 0);
    try std.testing.expectEqualSlices(u8, raw, &code);
}

test "ELF separates constants, initialized and zero-initialized storage" {
    const table = try Object.open(@embedFile("table.o"));
    const data = try table.find(".data");
    const rodata = try table.find(".rodata");
    try expect(data.flags.shf.WRITE and !rodata.flags.shf.WRITE);
    try std.testing.expectEqualSlices(u8, @embedFile("table.bin.dm")[0..8], table.payload(data));
    try std.testing.expectEqualSlices(u8, @embedFile("table.bin.dm")[8..], table.payload(rodata));
    const obj = try Object.open(@embedFile("external.o"));
    const bss = try obj.find(".bss");
    try equal(.NOBITS, bss.type);
    try equal(16, bss.size);
    const rel = try obj.find(".rela.text");
    const table_header = obj.section(rel.link);
    const names = obj.payload(obj.section(table_header.link));
    var external = false;
    for (0..rel.size / rel.entsize) |i| {
        const r = read(Elf.Rela, obj.payload(rel), i * rel.entsize);
        if (r.info.type != 15) continue;
        const sym = read(Elf.Sym, obj.payload(table_header), @as(usize, r.info.sym) * table_header.entsize);
        try equal(0, sym.shndx);
        try equal(.GLOBAL, sym.info.bind);
        try std.testing.expectEqualStrings("measure", std.mem.sliceTo(names[sym.name..], 0));
        external = true;
    }
    try expect(external);
}
