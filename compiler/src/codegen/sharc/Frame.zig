const std = @import("std");
const Air = @import("../../Air.zig");
const CodeGen = @import("CodeGen.zig");
const calls = @import("calls.zig");
const Frame = @This();
const Ref = Air.Inst.Ref;
const Value = @import("../../Value.zig");

const Slot = struct { offset: i32, address: bool };
slots: std.array_hash_map.Auto(Ref, Slot) = .empty,
returns: std.ArrayList(usize) = .empty,
words: i32 = 0,

pub fn deinit(frame: *Frame, gpa: std.mem.Allocator) void {
    frame.slots.deinit(gpa);
    frame.returns.deinit(gpa);
}

pub fn reserve(frame: *Frame, cg: *CodeGen, ref: Ref, bytes: u64) CodeGen.Error!i32 {
    if (bytes == 0 or bytes % 4 != 0 or bytes / 4 > @as(u32, @intCast(0x3fffffff - frame.words)))
        return cg.fail("invalid SHARC stack allocation size: {d} bytes", .{bytes});
    const first = frame.words + 1;
    frame.words += @intCast(bytes / 4);
    const address = cg.air.instructions.items(.tag)[@backingInt(ref.toIndex().?)] == .alloc;
    try frame.slots.put(cg.zcu.gpa, ref, .{ .offset = first, .address = address });
    return first;
}

pub fn releaseTemps(frame: *Frame, cg: *CodeGen) void {
    for (&cg.regs) |*held| {
        if (held.*) |ref| {
            if (frame.slots.contains(ref)) held.* = null;
        }
    }
}

pub fn localSlot(frame: *Frame, ref: Ref) ?i32 {
    const slot = frame.slots.get(ref) orelse return null;
    return if (slot.address) slot.offset else null;
}

pub fn storeLocal(cg: *CodeGen, inst: Air.Inst.Index, slot: i32, ref: Ref) CodeGen.Error!void {
    const ty = cg.air.typeOf(ref, &cg.zcu.intern_pool);
    if (ref.toInterned()) |idx| {
        const val = Value.fromInterned(idx);
        if (val.isUndef(cg.zcu) or ty.zigTypeTag(cg.zcu) == .array or ty.zigTypeTag(cg.zcu) == .@"struct") {
            if (val.isUndef(cg.zcu) and cg.air.instructions.items(.tag)[@backingInt(inst)] == .store) return;
            const bytes = try cg.zcu.gpa.alloc(u8, @intCast(ty.abiSize(cg.zcu)));
            defer cg.zcu.gpa.free(bytes);
            val.writeToMemory(cg.zcu, bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return cg.fail("unsupported SHARC local initializer: {t}", .{err}),
            };
            const tmp = try cg.allocate(.none);
            defer cg.regs[tmp] = null;
            for (0..bytes.len / 4) |i| {
                const bits = std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
                try cg.emit(.{ .immediate = .{ .reg = tmp, .value = bits } });
                try calls.stackAccess(cg, tmp, slot + @as(i32, @intCast(i)), true);
            }
            return;
        }
    }
    try @import("memory.zig").checkValue(cg, ty);
    const reg = try cg.operand(ref);
    try calls.stackAccess(cg, reg, slot, true);
    if (cg.live.operandDies(inst, 1) or ref.toInterned() != null) cg.regs[reg] = null;
}

pub fn after(frame: *Frame, cg: *CodeGen, inst: Air.Inst.Index) CodeGen.Error!void {
    frame.releaseTemps(cg);
    if (std.mem.countScalar(?Ref, &cg.regs, null) >= 7) return;
    for (&cg.regs, 0..) |*held, i| {
        if (held.* != inst.toRef()) continue;
        const slot = try frame.reserve(cg, inst.toRef(), 4);
        try calls.stackAccess(cg, @intCast(i), slot, true);
        held.* = null;
        return;
    }
}

pub fn reload(_: *Frame, cg: *CodeGen, ref: Ref, slot: Slot) CodeGen.Error!u4 {
    const reg = try cg.allocate(ref);
    if (!slot.address) {
        try calls.stackAccess(cg, reg, slot.offset, false);
        return reg;
    }
    const tmp = try cg.allocate(.none);
    defer cg.regs[tmp] = null;
    try cg.emit(.{ .move = .{ .dst = reg, .src = 0x17 } });
    try cg.emit(.{ .immediate = .{ .reg = tmp, .value = @intCast(slot.offset) } });
    try cg.emit(.{ .compute = .{ .operation = .{ .binary = .{ .op = .add, .dst = reg, .x = reg, .y = tmp } } } });
    try @import("arithmetic.zig").immediateShift(cg, .lshift, reg, reg, 2);
    return reg;
}

pub fn restore(frame: *Frame, cg: *CodeGen) CodeGen.Error!void {
    try frame.returns.append(cg.zcu.gpa, cg.mir.instructions.items.len);
    try calls.adjust(cg, 0);
}

pub fn finish(frame: *Frame, cg: *CodeGen) void {
    const code = cg.mir.instructions.items;
    code[0].modify.offset = -frame.words;
    for (frame.returns.items) |site| code[site].modify.offset = frame.words;
}
