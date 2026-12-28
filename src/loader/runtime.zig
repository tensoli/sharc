const std = @import("std");
const listing = @import("../listing.zig");

const Entry = struct { u8, []const u8 };
const Section = struct { first: u48, length: u8, digest: u64, entries: []const Entry };
const interrupts = [_]Entry{
    .{ 0, "_interruptss" }, .{ 3, "_interruptcb" }, .{ 6, "_interruptf" }, .{ 9, "_interrupts" }, .{ 12, "_interrupt" },
};
const conversions = [_]Entry{ .{ 0, "___dtoi" }, .{ 9, "___dtoui" } };
const sections = [_]Section{
    .{ .first = 0x140900000000, .length = 6, .digest = 0x8960beff9e5d4985, .entries = &.{ .{ 0, "modify_two_instrs" }, .{ 1, "modify_instr" } } },
    .{ .first = 0x073e0400000e, .length = 90, .digest = 0xca8632a9d0da739a, .entries = &interrupts },
    .{ .first = 0x073e0400000e, .length = 90, .digest = 0x2e378e64a15c9bbb, .entries = &interrupts },
    .{ .first = 0x013e000c40c0, .length = 8, .digest = 0xf3968df2e323f2d1, .entries = &.{.{ 0, "___float_divide" }} },
    .{ .first = 0xac0400000001, .length = 18, .digest = 0x385e369debb19827, .entries = &conversions },
    .{ .first = 0xac0400000001, .length = 18, .digest = 0xc7fc06e9fd6d7446, .entries = &conversions },
    .{ .first = 0x013e00021cc0, .length = 9, .digest = 0x30b82f2099bb48cc, .entries = &.{.{ 0, "_memset" }} },
    .{ .first = 0x023e1010d420, .length = 21, .digest = 0x8bb47c22a9921cd0, .entries = &.{.{ 0, "___lib_dtoi" }} },
    .{ .first = 0x77bf818ca000, .length = 12, .digest = 0x226ef115796d0b39, .entries = &.{.{ 0, "___lib_itod" }} },
    .{ .first = 0x0f023f800000, .length = 35, .digest = 0xb4039f15f238fabd, .entries = &.{ .{ 0, "___lib_dtox" }, .{ 15, "___lib_xtod" } } },
    .{ .first = 0x5ffe838cac80, .length = 20, .digest = 0x38c2a075af533185, .entries = &.{.{ 0, "_meanf" }} },
};

fn fingerprint(seg: listing.Segment, pc: u32, length: u8) u64 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (0..length) |i| {
        var bytes: [6]u8 = undefined;
        std.mem.writeInt(u48, &bytes, seg.word(pc + @as(u32, @intCast(i))), .big);
        hash.update(&bytes);
    }
    const digest = hash.finalResult();
    return std.mem.readInt(u64, digest[0..8], .big);
}

pub fn identify(index: *listing.Index, segments: []const listing.Segment) !void {
    for (segments) |seg| {
        const words = seg.code.len / 6;
        for (0..words) |i| {
            const pc = seg.base + @as(u32, @intCast(i));
            const first = seg.word(pc);
            for (sections) |section| {
                if (section.first != first or section.length > words - i) continue;
                if (fingerprint(seg, pc, section.length) != section.digest) continue;
                for (section.entries) |entry| try index.names.put(index.arena, pc + entry[0], entry[1]);
            }
        }
    }
}

test "first instruction alone never identifies a runtime section" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var index: listing.Index = .{ .arena = arena.allocator() };
    var code: [36]u8 = @splat(0);
    std.mem.writeInt(u48, code[0..6], sections[0].first, .little);
    try identify(&index, &.{.{ .base = 0x9000, .code = &code }});
    try std.testing.expectEqual(0, index.names.count());
}
