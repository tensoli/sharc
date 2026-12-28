const std = @import("std");
const Air = @import("../../Air.zig");
const Value = @import("../../Value.zig");
const CodeGen = @import("CodeGen.zig");
const Instruction = @import("instruction.zig").Instruction;

fn immediate(cg: *CodeGen, ref: Air.Inst.Ref) ?u32 {
    if (cg.air.typeOf(ref, &cg.zcu.intern_pool).toIntern() != .u32_type) return null;
    const value = Value.fromInterned(ref.toInterned() orelse return null);
    if (value.isUndef(cg.zcu)) return null;
    return std.math.cast(u32, value.getUnsignedInt(cg.zcu) orelse return null);
}

pub fn decode(cg: *CodeGen, inst: Air.Inst.Index) CodeGen.Error!?Instruction {
    const call = cg.air.unwrapCall(inst);
    const callee = call.callee.toInterned() orelse return null;
    const target = Value.fromInterned(callee).pointerNav(cg.zcu) orelse return null;
    const ip = &cg.zcu.intern_pool;
    const nav = ip.getNav(target);
    if (!nav.resolved.?.is_extern_decl) return null;
    const name = nav.name.toSlice(ip);
    const nop = std.mem.eql(u8, name, "__zig_sharc_nop");
    const clear = std.mem.eql(u8, name, "__zig_sharc_clear_bits");
    if (!nop and !clear and !std.mem.eql(u8, name, "__zig_sharc_set_bits")) return null;
    if (cg.air.typeOfIndex(inst, ip).toIntern() != .void_type or call.args.len != @as(usize, if (nop) 0 else 2))
        return cg.fail("invalid SHARC intrinsic signature", .{});
    if (nop) return .nop;
    const reg = immediate(cg, call.args[0]) orelse return cg.fail("SHARC register must be a constant u32", .{});
    const mask = immediate(cg, call.args[1]) orelse return cg.fail("SHARC mask must be a constant u32", .{});
    if (reg < 9 or reg > 14) return cg.fail("invalid SHARC system register", .{});
    if (reg == 12 and mask != 0x80000) return cg.fail("SHARC ASTAT only supports FLAG0 (0x80000)", .{});
    return .{ .system_bit = .{ .reg = @intCast(reg), .clear = clear, .mask = mask } };
}
