const std = @import("std");
const CodeGen = @import("CodeGen.zig");
const Air = @import("../../Air.zig");
const Instruction = @import("instruction.zig").Instruction;

pub fn lower(cg: *CodeGen, input: Air.UnwrappedAsm) CodeGen.Error!void {
    if (!input.is_volatile or input.inputs.len != 0 or input.outputs.len != 0)
        return cg.fail("SHARC inline assembly requires volatile assembly without operands", .{});
    const inst = parse(input.source) orelse
        return cg.fail("unsupported SHARC assembly: '{s}'", .{input.source});
    try cg.emit(inst);
}

pub fn isNop(input: Air.UnwrappedAsm) bool {
    if (!input.is_volatile or input.inputs.len != 0 or input.outputs.len != 0) return false;
    return (parse(input.source) orelse return false) == .nop;
}

fn parse(source: []const u8) ?Instruction {
    var tokens = std.mem.tokenizeAny(u8, source, " \t\r\n");
    const op = tokens.next() orelse return null;
    if (std.mem.eql(u8, op, "NOP")) return if (tokens.next() == null) .nop else null;
    if (!std.mem.eql(u8, op, "BIT")) return null;
    const action = tokens.next() orelse return null;
    const clear = std.mem.eql(u8, action, "CLEAR");
    if (!clear and !std.mem.eql(u8, action, "SET")) return null;
    const name = tokens.next() orelse return null;
    const reg: u4 = if (std.mem.eql(u8, name, "IMASK"))
        0xd
    else if (std.mem.eql(u8, name, "MODE1"))
        0xb
    else if (std.mem.eql(u8, name, "MODE2"))
        0xa
    else if (std.mem.eql(u8, name, "STKY"))
        0xe
    else if (std.mem.eql(u8, name, "ASTAT"))
        0xc
    else if (std.mem.eql(u8, name, "IRPTL"))
        9
    else
        return null;
    const mask = std.fmt.parseUnsigned(u32, tokens.next() orelse return null, 0) catch return null;
    if (reg == 0xc and mask != 0x80000) return null;
    if (tokens.next() != null) return null;
    return .{ .system_bit = .{ .reg = reg, .clear = clear, .mask = mask } };
}
