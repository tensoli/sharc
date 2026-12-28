const Relocation = @import("elf/format.zig").Relocation;
const std = @import("std");
const Object = @import("elf/Object.zig");
const Allocator = std.mem.Allocator;

pub const Layout = struct {
    internal_base: u24 = 0x8100,
    pm_base: u24,
    dm_base: u30,
    entry: []const u8,
};

pub const Symbol = struct {
    name: []const u8,
    global: bool,
    function: bool,
    section: Object.Code = .text,
    offset: u32,
    size: u32,
};

pub const Image = struct {
    internal_count: u16 = 0,
    noinit_size: u32 = 0,
    layout: Layout,
    entry: u24,
    code: []const u8,
    data: []const u8,
    symbols: []const Symbol,
    exports: std.array_hash_map.String(u24),

    pub fn address(image: Image, offset: u32) u32 {
        if (offset < image.internal_count) return image.layout.internal_base + offset;
        return image.layout.pm_base + (offset - image.internal_count);
    }

    pub fn exportMap(image: Image, arena: Allocator) ![]const u8 {
        var map: std.ArrayList(u8) = .empty;
        for (image.exports.keys(), image.exports.values()) |name, offset| {
            const quoted = try std.json.Stringify.valueAlloc(arena, name, .{});
            try map.print(arena, "{s}: {d}\n", .{ quoted, offset });
        }
        return map.items;
    }
};

const Input = struct {
    object: Object,
    start: usize,
    values: []u32,
};

fn relocate(code: []u8, input: Input, exports: *const std.array_hash_map.String(u24)) !void {
    for (input.object.relocations) |r| {
        const index = r.info.sym - 1;
        const sym = input.object.symbols[index];
        const pos = input.start + r.offset;
        const word = code[pos..][0..6];
        switch (r.info.type) {
            @backingInt(Relocation.dm32) => {
                if (word[5] != 0x0f or sym.value == .external or sym.value == .function) return error.InvalidDataRelocation;
                const addr = @as(i64, input.values[index]) + r.addend;
                std.mem.writeInt(u32, word[0..4], std.math.cast(u32, addr) orelse return error.DataAddressOverflow, .little);
            },
            @backingInt(Relocation.pcrel24) => {
                if (word[5] != 0x07) return error.InvalidBranchRelocation;
                const target: i64 = switch (sym.value) {
                    .external => exports.get(sym.name) orelse return error.UndefinedSymbol,
                    .function => input.values[index],
                    else => return error.InvalidBranchRelocation,
                };
                const dest = target + r.addend;
                if (dest < 0 or dest >= code.len / 6) return error.BranchOutsideProgram;
                const delta = dest - @as(i64, @intCast(pos / 6));
                std.mem.writeInt(i24, word[0..3], std.math.cast(i24, delta) orelse return error.BranchOutOfRange, .little);
            },
            else => return error.UnsupportedRelocation,
        }
    }
}

pub fn link(arena: Allocator, objects: []const []const u8, layout: Layout) !Image {
    const parsed = try arena.alloc(Object, objects.len);
    for (objects, parsed) |bytes, *obj| obj.* = try Object.parse(arena, bytes);
    return linkParsed(arena, parsed, layout);
}

pub fn linkParsed(arena: Allocator, objects: []const Object, layout: Layout) !Image {
    const inputs = try arena.alloc(Input, objects.len);
    var code: std.ArrayList(u8) = .empty;
    var data: std.ArrayList(u8) = .empty;
    var initialized_size: u64 = 0;
    for (objects) |obj| initialized_size += obj.dataSize().initialized;
    var noinit_size: u32 = 0;
    var symbols: std.ArrayList(Symbol) = .empty;
    var exports: std.array_hash_map.String(u24) = .empty;
    for (inputs, objects) |*input, obj| {
        const start = code.items.len;
        if (@as(u64, layout.pm_base) + start / 6 + obj.text.len / 6 > 1 << 24) return error.ProgramTooLarge;
        try code.appendSlice(arena, obj.text);
        input.* = .{ .object = obj, .start = start, .values = try arena.alloc(u32, obj.symbols.len) };
        for (obj.symbols, input.values) |s, *value| {
            var sym: Symbol = .{ .name = s.name, .global = s.global, .function = s.value == .function, .offset = undefined, .size = undefined };
            switch (s.value) {
                .external => continue,
                .function => |f| {
                    sym.section = f.section;
                    sym.offset = @intCast(start + f.offset);
                    sym.size = f.size;
                    value.* = sym.offset / 6;
                    if (s.global) {
                        const entry = try exports.getOrPut(arena, s.name);
                        if (entry.found_existing) return error.DuplicateExport;
                        entry.value_ptr.* = @intCast(value.*);
                    }
                },
                .noinit => |size| {
                    if (layout.dm_base == 0) return error.NullDataBase;
                    const offset = initialized_size + noinit_size;
                    const address = @as(u64, layout.dm_base) * 4 + offset;
                    if (address + size > 1 << 32) return error.DataAddressOverflow;
                    sym.offset = @intCast(offset);
                    sym.size = size;
                    value.* = @intCast(address);
                    noinit_size += size;
                },
                .initialized, .zeros => {
                    if (layout.dm_base == 0) return error.NullDataBase;
                    const size: u32 = switch (s.value) {
                        .initialized => |init| @intCast(init.len),
                        .zeros => |size| size,
                        else => unreachable,
                    };
                    const address = @as(u64, layout.dm_base) * 4 + data.items.len;
                    if (address + size > 1 << 32) return error.DataAddressOverflow;
                    value.* = @intCast(address);
                    sym.offset = @intCast(data.items.len);
                    sym.size = size;
                    if (s.value == .zeros) {
                        try data.appendNTimes(arena, 0, size);
                    } else try data.appendSlice(arena, s.value.initialized);
                },
            }
            try symbols.append(arena, sym);
        }
    }
    const entry = exports.get(layout.entry) orelse return error.UnknownEntry;
    for (inputs) |input| try relocate(code.items, input, &exports);
    return .{
        .layout = layout,
        .entry = entry,
        .code = code.items,
        .data = data.items,
        .noinit_size = noinit_size,
        .symbols = symbols.items,
        .exports = exports,
    };
}

test "PC-relative calls resolve forward and backward in words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var code: [18]u8 = @splat(0);
    code[5] = 7;
    code[17] = 7;
    const symbols = [_]Object.Symbol{.{ .name = "target", .global = true, .value = .external }};
    const calls = [_]std.elf.Elf32.Rela{
        .{ .offset = 0, .info = .{ .sym = 1, .type = 15 }, .addend = 0 },
        .{ .offset = 12, .info = .{ .sym = 1, .type = 15 }, .addend = 0 },
    };
    const input: Input = .{ .start = 0, .object = .{ .text = &code, .symbols = &symbols, .relocations = &calls }, .values = &.{} };
    var exports: std.array_hash_map.String(u24) = .empty;
    try std.testing.expectError(error.UndefinedSymbol, relocate(&code, input, &exports));
    try exports.put(arena.allocator(), "target", 1);
    try relocate(&code, input, &exports);
    try std.testing.expectEqual(1, std.mem.readInt(i24, code[0..3], .little));
    try std.testing.expectEqual(-1, std.mem.readInt(i24, code[12..15], .little));
}
