const Relocation = @import("elf/format.zig").Relocation;
const std = @import("std");
const Object = @import("elf/Object.zig");
const Image = @import("linker.zig").Image;

pub fn split(arena: std.mem.Allocator, image: *Image, obj: Object, capacity: u16, require_external: bool) !void {
    if (@as(u32, image.layout.internal_base) + capacity > 0x1000000) return error.ProgramTooLarge;
    const count = image.code.len / 6;
    var external_start: ?usize = null;
    if (count <= capacity) {
        var prioritized = false;
        var smallest = image.code.len;
        for (image.symbols) |sym| {
            if (!sym.function) continue;
            if (sym.section == .internal) prioritized = true;
            if (sym.section == .text and sym.offset / 6 != image.entry and sym.size < smallest) {
                external_start = sym.offset / 6;
                smallest = sym.size;
            }
        }
        if (!require_external or !prioritized or external_start == null) {
            image.layout.pm_base = image.layout.internal_base;
            return;
        }
    }
    const offsets = try arena.alloc(u32, count);
    @memset(offsets, std.math.maxInt(u32));
    const code = try arena.alloc(u8, image.code.len);
    var next: u32 = 0;
    for (0..4) |pass| {
        const external = pass == 3;
        if (external) image.internal_count = @intCast(next);
        for (image.symbols) |sym| {
            if (!sym.function) continue;
            const priority: usize = switch (sym.section) {
                .text => 2,
                .internal => 1,
                else => 0,
            };
            if (pass < priority) continue;
            const start = sym.offset / 6;
            const n = sym.size / 6;
            if (offsets[start] != std.math.maxInt(u32)) continue;
            if (!external and (start == external_start or next + n > capacity)) continue;
            for (offsets[start..][0..n]) |*offset| {
                if (offset.* != std.math.maxInt(u32)) return error.OverlappingFunctions;
                offset.* = next;
                next += 1;
            }
            @memcpy(code[(next - n) * 6 ..][0..sym.size], image.code[sym.offset..][0..sym.size]);
        }
    }
    if (next != count or image.internal_count == 0) return error.IncompletePlacement;
    for (obj.relocations) |rel| {
        if (rel.info.type == @backingInt(Relocation.dm32)) continue;
        if (rel.info.type != @backingInt(Relocation.pcrel24)) return error.InvalidBranchRelocation;
        const site = rel.offset / 6;
        const delta = std.mem.readInt(i24, image.code[rel.offset..][0..3], .little);
        const target: usize = @intCast(@as(i64, site) + delta);
        const adjusted = @as(i64, image.address(offsets[target])) - image.address(offsets[site]);
        std.mem.writeInt(i24, code[offsets[site] * 6 ..][0..3], std.math.cast(i24, adjusted) orelse return error.BranchOutOfRange, .little);
    }
    const symbols = try arena.dupe(@import("linker.zig").Symbol, image.symbols);
    for (symbols) |*sym| {
        if (sym.function) sym.offset = offsets[sym.offset / 6] * 6;
    }
    for (image.exports.values()) |*value| value.* = @intCast(offsets[value.*]);
    image.entry = @intCast(offsets[image.entry]);
    image.symbols = symbols;
    image.code = code;
}

test "priority moves a whole function and its alias across two relative calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const first = 0x1f00 * 6;
    const code = try alloc.alloc(u8, first + 6);
    @memset(code, 0);
    code[5] = 7;
    code[first + 5] = 7;
    const hot: @FieldType(Object.Symbol, "value") = .{ .function = .{ .offset = first, .size = 6, .section = .internal } };
    const obj: Object = .{
        .text = code,
        .symbols = &.{
            .{ .name = "start", .global = true, .value = .{ .function = .{ .offset = 0, .size = first } } },
            .{ .name = "alias", .global = true, .value = hot },
            .{ .name = "hot", .global = true, .value = hot },
        },
        .relocations = &.{
            .{ .offset = 0, .info = .{ .sym = 2, .type = 15 }, .addend = 0 },
            .{ .offset = first, .info = .{ .sym = 1, .type = 15 }, .addend = 0 },
        },
    };
    var image = try @import("linker.zig").linkParsed(alloc, &.{obj}, .{ .entry = "start", .pm_base = 0x80000, .dm_base = 0 });
    try split(alloc, &image, obj, 0x1f00, false);
    try std.testing.expectEqual(1, image.internal_count);
    try std.testing.expectEqual(0x80000, image.address(image.entry));
    try std.testing.expectEqual(0x8100, image.address(image.exports.get("alias").?));
    try std.testing.expectEqual(0x80000 - 0x8100, std.mem.readInt(i24, image.code[0..3], .little));
    try std.testing.expectEqual(0x8100 - 0x80000, std.mem.readInt(i24, image.code[6..9], .little));
}
