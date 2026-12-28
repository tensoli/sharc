const std = @import("std");
const Instruction = @import("isa").Instruction;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;

test {
    _ = @import("elf.zig");
}

test "typed system operations and delay loops match their assembly encodings" {
    try std.testing.expectEqualSlices(u8, @embedFile("system_bits.bin"), @embedFile("intrinsics.bin"));
    try std.testing.expectEqualSlices(u8, @embedFile("delay.bin"), @embedFile("intrinsic_delay.bin"));
}

fn word(code: []const u8, pc: usize) u48 {
    return std.mem.readInt(u48, code[pc * 6 ..][0..6], .little);
}

fn checkCode(code: []const u8) !void {
    try expect(code.len != 0 and code.len % 6 == 0);
    const count = code.len / 6;
    for (0..count) |pc| {
        const bits = word(code, pc);
        const inst = try Instruction.decode(bits);
        try equal(bits, inst.encode());
        const displacement: i32 = switch (inst) {
            .branch => |b| b.target.relative,
            .register_loop => |l| l.offset,
            .counted_loop => |l| l.offset,
            else => continue,
        };
        const target = @as(i64, @intCast(pc)) + displacement;
        try expect(target >= 0 and target < count);
    }
}

test "all emitted instructions round trip and control transfers stay inside the program" {
    @setEvalBranchQuota(10000);
    inline for (@import("fixtures").names) |name| {
        const bin = comptime if (std.mem.eql(u8, name, "target")) "add.bin" else name ++ ".bin";
        try checkCode(@embedFile(bin));
    }
}

test "independent arithmetic shares instructions with register moves and stack reloads" {
    const records = @embedFile("records.bin");
    const pressure = @embedFile("pressure.bin");
    var moved = false;
    var loaded = false;
    for (0..records.len / 6) |pc| {
        const inst = try Instruction.decode(word(records, pc));
        if (inst == .move and inst.move.compute == .binary) moved = true;
    }
    for (0..pressure.len / 6) |pc| {
        const inst = try Instruction.decode(word(pressure, pc));
        if (inst == .displaced and inst.displaced.index == 7 and
            inst.displaced.direction == .load and inst.displaced.compute == .binary) loaded = true;
    }
    try expect(moved);
    try expect(loaded);
}

test "register ABI and six-byte little-endian instruction encoding" {
    try std.testing.expectEqualSlices(u8, &.{ 0x48, 0x10, 0, 0, 0x3e, 1, 0, 0, 0, 0, 0x3e, 0x0a }, @embedFile("add.bin"));
    try equal(0x023e00000208, word(@embedFile("advance.bin"), 0));
    try equal(0x013e00030040, word(@embedFile("magnitude.bin"), 0));
}

test "constant argument loads directly into R8 before the call" {
    const code = @embedFile("constant_arg.bin");
    try equal(0x0f0800000025, word(code, 0));
    const call = try Instruction.decode(word(code, 1));
    try expect(call == .branch and call.branch.kind == .call);
}

test "entry selection reorders functions and map offsets together" {
    try std.testing.expectEqualStrings("\"add\": 0\n\"reset\": 2\n", @embedFile("api.bin.map.yaml"));
    try std.testing.expectEqualStrings("\"reset\": 0\n\"add\": 1\n", @embedFile("named.bin.map.yaml"));
    try std.testing.expectEqualSlices(u8, @embedFile("add.bin"), @embedFile("api.bin")[0..12]);
    try std.testing.expectEqualSlices(u8, @embedFile("add.bin"), @embedFile("named.bin")[6..]);
}

test "global initializers are stored once in first-reference order" {
    try std.testing.expectEqualSlices(u8, &.{ 7, 0, 0, 0 }, @embedFile("shared.bin.dm"));
    const data = @embedFile("table.bin.dm");
    try equal(24, data.len);
    for ([_]u32{ 0, 12, 3, 5, 11, 17 }, 0..) |value, i|
        try equal(value, std.mem.readInt(u32, data[4 * i ..][0..4], .little));
}
