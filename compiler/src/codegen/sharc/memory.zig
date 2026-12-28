const CodeGen = @import("CodeGen.zig");
const immediateShift = @import("arithmetic.zig").immediateShift;
const Air = @import("../../Air.zig");
const Type = @import("../../Type.zig");
const Error = CodeGen.Error;
const Ref = Air.Inst.Ref;
const Index = Air.Inst.Index;

fn integer(ty: Type) bool {
    return switch (ty.toIntern()) {
        .i32_type, .u32_type, .usize_type => true,
        else => false,
    };
}

fn word(ty: Type) bool {
    return integer(ty) or ty.toIntern() == .f32_type;
}

pub fn checkValue(cg: *CodeGen, ty: Type) Error!void {
    if (!word(ty)) try checkPointer(cg, ty);
}

fn checkPointer(cg: *CodeGen, ty: Type) Error!void {
    const size = ty.ptrSizeOrNull(cg.zcu) orelse return cg.fail("SHARC requires a 32-bit scalar or word pointer", .{});
    const ptr = ty.ptrInfo(cg.zcu);
    const child = ty.childType(cg.zcu);
    const aggregate = switch (child.zigTypeTag(cg.zcu)) {
        .array => true,
        .pointer => child.ptrSizeOrNull(cg.zcu) != .slice,
        .@"struct" => child.containerLayout(cg.zcu) != .@"packed",
        else => false,
    };
    if ((size != .one and size != .many) or ptr.flags.address_space != .generic or
        ptr.flags.vector_index != .none or ptr.packed_offset.host_size != 0 or
        (!word(child) and !aggregate) or (ty.ptrAlignment(cg.zcu).toByteUnits() orelse 0) < 4)
        return cg.fail("SHARC requires a four-byte aligned pointer to a word, array or unpacked struct", .{});
}

fn typeOf(cg: *CodeGen, ref: Ref) Type {
    return cg.air.typeOf(ref, &cg.zcu.intern_pool);
}

pub fn isLocal(cg: *CodeGen, ref: Ref) bool {
    if (cg.frame != null) return false;
    var cursor = ref;
    while (cursor.toIndex()) |i| {
        switch (cg.air.instructions.items(.tag)[@backingInt(i)]) {
            .alloc => return true,
            .ptr_cast => cursor = cg.air.instructions.items(.data)[@backingInt(i)].ty_op.operand,
            else => return false,
        }
    }
    return false;
}

pub fn local(cg: *CodeGen, ref: Ref) Error!u4 {
    for (cg.regs, 0..) |held, i| if (held == ref) return @intCast(i);
    return cg.fail("unavailable SHARC register local", .{});
}

fn consume(cg: *CodeGen, inst: Index, comptime n: u1, reg: u4) void {
    if (cg.live.operandDies(inst, n) or cg.regs[reg].?.toInterned() != null) cg.regs[reg] = null;
}

fn absoluteWord(cg: *CodeGen, ref: Ref) ?u32 {
    const index = ref.toInterned() orelse return null;
    const key = cg.zcu.intern_pool.indexToKey(index);
    if (key != .ptr or key.ptr.base_addr != .int or key.ptr.byte_offset % 4 != 0) return null;
    return @intCast(key.ptr.byte_offset / 4);
}

pub fn lower(cg: *CodeGen, inst: Index, tag: Air.Inst.Tag) Error!void {
    const data = cg.air.instructions.items(.data)[@backingInt(inst)];
    const unused = cg.live.isUnused(inst);
    const result = inst.toRef();
    switch (tag) {
        .alloc => {
            const ty = typeOf(cg, result).childType(cg.zcu);
            if (cg.frame) |*frame| {
                if (unused) return;
                try checkPointer(cg, typeOf(cg, result));
                if ((typeOf(cg, result).ptrAlignment(cg.zcu).toByteUnits() orelse 4) > 4)
                    return cg.fail("SHARC stack locals require at most four-byte alignment", .{});
                _ = try frame.reserve(cg, result, ty.abiSize(cg.zcu));
                return;
            }
            switch (ty.zigTypeTag(cg.zcu)) {
                .array, .@"struct" => return error.NeedFrame,
                else => try checkValue(cg, ty),
            }
            if (!unused) _ = try cg.allocate(result);
        },
        .ptr_cast, .bit_cast => {
            const ref = data.ty_op.operand;
            if (tag == .ptr_cast and isLocal(cg, ref)) {
                if (!cg.live.operandDies(inst, 0) or
                    typeOf(cg, ref).childType(cg.zcu).toIntern() != data.ty_op.ty.childType(cg.zcu).toIntern())
                    return error.NeedFrame;
                cg.regs[try local(cg, ref)] = if (unused) null else result;
                return;
            }
            if (tag == .bit_cast) {
                if (!word(typeOf(cg, ref)) or !word(data.ty_op.ty))
                    return cg.fail("SHARC bit casts require 32-bit scalars", .{});
            } else {
                try checkPointer(cg, typeOf(cg, ref));
                try checkPointer(cg, data.ty_op.ty);
            }
            const src = try cg.operand(ref);
            consume(cg, inst, 0, src);
            if (!unused) try cg.move(try cg.allocate(result), src);
        },
        .load => {
            const ptr = data.ty_op.operand;
            try checkValue(cg, data.ty_op.ty);
            if (cg.frame) |*frame| {
                if (frame.bindings.get(ptr)) |slot| {
                    try frame.slots.put(cg.zcu.gpa, result, .{ .offset = slot, .address = true });
                    return;
                }
                if (frame.localSlot(ptr)) |slot| {
                    const dst = try cg.allocate(result);
                    try @import("calls.zig").stackAccess(cg, dst, slot, false);
                    if (unused) cg.regs[dst] = null;
                    return;
                }
            }
            if (isLocal(cg, ptr)) {
                const src = try local(cg, ptr);
                consume(cg, inst, 0, src);
                if (!unused) try cg.move(try cg.allocate(result), src);
            } else {
                try checkPointer(cg, typeOf(cg, ptr));
                if (absoluteWord(cg, ptr)) |addr| {
                    const dst = try cg.allocate(result);
                    try cg.emit(.{ .direct = .{ .direction = .load, .space = .dm, .reg = dst, .address = addr } });
                    if (unused) cg.regs[dst] = null;
                    return;
                }
                const src = try cg.operand(ptr);
                try address(cg, src, ptr);
                consume(cg, inst, 0, src);
                try readWord(cg, inst);
            }
        },
        .store, .store_safe => {
            const ptr = data.bin_op.lhs;
            if (cg.frame) |*frame| {
                if (frame.localSlot(ptr)) |slot|
                    return @import("Frame.zig").storeLocal(cg, inst, slot, data.bin_op.rhs);
            }
            try checkValue(cg, typeOf(cg, data.bin_op.rhs));
            const src = try cg.operand(data.bin_op.rhs);
            if (isLocal(cg, ptr)) {
                const dst = try local(cg, ptr);
                try cg.move(dst, src);
                consume(cg, inst, 0, dst);
            } else {
                try checkPointer(cg, typeOf(cg, ptr));
                if (absoluteWord(cg, ptr)) |addr| {
                    try cg.emit(.{ .direct = .{ .direction = .store, .space = .dm, .reg = src, .address = addr } });
                    consume(cg, inst, 1, src);
                    return;
                }
                const dst = try cg.operand(ptr);
                try address(cg, dst, ptr);
                try cg.emit(.{ .indexed = .{ .direction = .store, .space = .dm, .reg = src, .index = 0, .offset = 0 } });
                consume(cg, inst, 0, dst);
            }
            consume(cg, inst, 1, src);
        },
        .ptr_add, .ptr_sub, .ptr_elem_ptr => {
            const bin = cg.air.extraData(Air.Bin, data.ty_pl.payload).data;
            try checkPointer(cg, data.ty_pl.ty);
            const stride = data.ty_pl.ty.childType(cg.zcu).abiSize(cg.zcu);
            const dst = try offsetPointer(cg, inst, bin.lhs, bin.rhs, tag == .ptr_sub, stride);
            if (unused) cg.regs[dst] = null;
        },
        .ptr_elem_val => {
            if (!word(typeOf(cg, result))) return cg.fail("SHARC element loads require a 32-bit scalar", .{});
            const dst = try offsetPointer(cg, inst, data.bin_op.lhs, data.bin_op.rhs, false, 4);
            try address(cg, dst, null);
            cg.regs[dst] = null;
            try readWord(cg, inst);
        },
        else => unreachable,
    }
}

pub fn foldLocalUpdate(cg: *CodeGen, ops: *const [3]Index, start: usize) void {
    const tags = cg.air.instructions.items(.tag);
    if (tags[@backingInt(ops[0])] != .load) return;
    const data = cg.air.instructions.items(.data);
    const ptr = data[@backingInt(ops[0])].ty_op.operand;
    const store = data[@backingInt(ops[2])].bin_op;
    if (store.lhs != ptr or store.rhs != ops[1].toRef() or !isLocal(cg, ptr)) return;
    const code = cg.mir.instructions.items[start..];
    if (code.len != 3 or code[0] != .move or code[2] != .move) return;
    const read = code[0].move;
    const write = code[2].move;
    if (read.src != write.dst or read.dst != write.src or cg.regs[read.dst] != null) return;
    const reg: u4 = @intCast(read.src);
    switch (code[1]) {
        .shift_immediate => |*s| {
            if (s.shift.x != read.dst or s.shift.dst != write.src) return;
            s.shift.x = reg;
            s.shift.dst = reg;
        },
        .compute => |*c| switch (c.operation) {
            .binary => |*b| {
                if (b.dst != write.src or b.x != read.dst or b.y == read.dst) return;
                b.x = reg;
                b.dst = reg;
            },
            .unary => |*u| {
                if (u.dst != write.src or u.x != read.dst) return;
                u.x = reg;
                u.dst = reg;
            },
            else => return,
        },
        else => return,
    }
    code[0] = code[1];
    cg.mir.instructions.items.len = start + 1;
}

const Displacement = struct { base: Ref, bytes: u32 };

fn fieldDisplacement(cg: *CodeGen, inst: Index, tag: Air.Inst.Tag) Error!Displacement {
    const data = cg.air.instructions.items(.data)[@backingInt(inst)];
    const field: Air.StructField = if (tag == .struct_field_ptr)
        cg.air.extraData(Air.StructField, data.ty_pl.payload).data
    else
        .{ .struct_operand = data.ty_op.operand, .field_index = switch (tag) {
            .struct_field_ptr_index_0 => 0,
            .struct_field_ptr_index_1 => 1,
            .struct_field_ptr_index_2 => 2,
            .struct_field_ptr_index_3 => 3,
            else => unreachable,
        } };
    const ty = typeOf(cg, field.struct_operand);
    try checkPointer(cg, ty);
    try checkPointer(cg, typeOf(cg, inst.toRef()));
    const container = ty.childType(cg.zcu);
    if (container.zigTypeTag(cg.zcu) != .@"struct") return cg.fail("SHARC requires a struct field", .{});
    const offset = container.structFieldOffset(field.field_index, cg.zcu);
    if (offset > 0xffffffff or offset % 4 != 0) return cg.fail("invalid SHARC field offset", .{});
    return .{ .base = field.struct_operand, .bytes = @intCast(offset) };
}

pub fn foldAccess(cg: *CodeGen, inst: Index, tag: Air.Inst.Tag, access: Index) Error!bool {
    switch (tag) {
        .ptr_elem_ptr, .struct_field_ptr, .struct_field_ptr_index_0, .struct_field_ptr_index_1, .struct_field_ptr_index_2, .struct_field_ptr_index_3 => {},
        else => return false,
    }
    const data = cg.air.instructions.items(.data)[@backingInt(access)];
    const store = switch (cg.air.instructions.items(.tag)[@backingInt(access)]) {
        .load => if (data.ty_op.operand == inst.toRef()) false else return false,
        .store, .store_safe => if (data.bin_op.lhs == inst.toRef() and data.bin_op.rhs != inst.toRef()) true else return false,
        else => return false,
    };
    if (!cg.live.operandDies(access, 0)) return false;
    const disp = if (tag == .ptr_elem_ptr) elem: {
        const pl = cg.air.instructions.items(.data)[@backingInt(inst)].ty_pl;
        const bin = cg.air.extraData(Air.Bin, pl.payload).data;
        const idx = bin.rhs.toInterned() orelse return false;
        const value = @import("../../Value.zig").fromInterned(idx);
        if (value.isUndef(cg.zcu) or !integer(typeOf(cg, bin.rhs))) return false;
        if (!word(pl.ty.childType(cg.zcu))) return false;
        try checkPointer(cg, typeOf(cg, bin.lhs));
        try checkPointer(cg, pl.ty);
        const elements: u32 = @truncate(@as(u64, @bitCast(value.toSignedInt(cg.zcu))));
        break :elem Displacement{ .base = bin.lhs, .bytes = elements *% 4 };
    } else try fieldDisplacement(cg, inst, tag);
    try checkValue(cg, if (store) typeOf(cg, data.bin_op.rhs) else data.ty_op.ty);
    const offset: i32 = @as(i32, @bitCast(disp.bytes)) >> 2;
    const source = if (store) try cg.operand(data.bin_op.rhs) else 0;
    if (cg.frame) |*frame| {
        if (frame.localSlot(disp.base)) |slot| {
            const reg = if (store) source else try cg.allocate(access.toRef());
            try @import("calls.zig").stackAccess(cg, reg, slot + offset, store);
            if (store) consume(cg, access, 1, source) else if (cg.live.isUnused(access)) {
                cg.regs[reg] = null;
            }
            return true;
        }
    }
    const base = try cg.operand(disp.base);
    try address(cg, base, disp.base);
    consume(cg, inst, 0, base);
    const reg = if (store) source else try cg.allocate(access.toRef());
    try cg.emit(.{ .indexed = .{ .direction = if (store) .store else .load, .space = .dm, .reg = reg, .index = 0, .offset = offset } });
    if (store) {
        if (source != base or cg.regs[source] != null) consume(cg, access, 1, source);
    } else if (cg.live.isUnused(access)) cg.regs[reg] = null;
    return true;
}

pub fn fieldPointer(cg: *CodeGen, inst: Index, tag: Air.Inst.Tag) Error!void {
    const field = try fieldDisplacement(cg, inst, tag);
    const offset = field.bytes;
    if (cg.frame) |*frame| {
        if (frame.localSlot(field.base)) |slot| {
            try frame.slots.put(cg.zcu.gpa, inst.toRef(), .{ .offset = slot + @as(i32, @intCast(offset / 4)), .address = true });
            return;
        }
    }
    const base = try cg.operand(field.base);
    consume(cg, inst, 0, base);
    if (cg.live.isUnused(inst)) return;
    const dst = try cg.allocate(inst.toRef());
    if (offset == 0) return cg.move(dst, base);
    const tmp = if (dst == base) try cg.allocate(.none) else dst;
    defer if (tmp != dst) {
        cg.regs[tmp] = null;
    };
    try cg.emit(.{ .immediate = .{ .reg = tmp, .value = @intCast(offset) } });
    try cg.emit(.{ .compute = .{ .operation = .{ .binary = .{ .op = .add, .dst = dst, .x = base, .y = tmp } } } });
}

fn offsetPointer(cg: *CodeGen, inst: Index, ptr: Ref, offset: Ref, subtract: bool, stride: u64) Error!u4 {
    try checkPointer(cg, typeOf(cg, ptr));
    if (stride == 0 or stride > 0xffffffff or stride % 4 != 0) return cg.fail("invalid SHARC element stride", .{});
    if (!integer(typeOf(cg, offset))) return cg.fail("SHARC pointer offsets require a 32-bit index", .{});
    const base = try cg.operand(ptr);
    const dst = if (offset.toInterned()) |idx| constant: {
        const value = @import("../../Value.zig").fromInterned(idx);
        if (value.isUndef(cg.zcu)) return cg.fail("undefined SHARC operand", .{});
        const elements: u32 = @truncate(@as(u64, @bitCast(value.toSignedInt(cg.zcu))));
        const bytes = elements *% @as(u32, @intCast(stride));
        if (bytes == 0) {
            consume(cg, inst, 0, base);
            const result = try cg.allocate(inst.toRef());
            try cg.move(result, base);
            return result;
        }
        const reg = try cg.allocate(inst.toRef());
        try cg.emit(.{ .immediate = .{ .reg = reg, .value = bytes } });
        break :constant reg;
    } else dynamic: {
        const index = try cg.operand(offset);
        const shift = @import("std").math.isPowerOfTwo(stride);
        if (shift) consume(cg, inst, 1, index);
        const reg = try cg.allocate(inst.toRef());
        if (shift) {
            try immediateShift(cg, .lshift, reg, index, @ctz(stride));
        } else {
            try cg.emit(.{ .immediate = .{ .reg = reg, .value = @intCast(stride) } });
            try cg.emit(.{ .compute = .{ .operation = .{ .binary = .{ .op = .mul_uui, .dst = reg, .x = index, .y = reg } } } });
            consume(cg, inst, 1, index);
        }
        break :dynamic reg;
    };
    try cg.emit(.{ .compute = .{ .operation = .{ .binary = .{ .op = if (subtract) .sub else .add, .dst = dst, .x = base, .y = dst } } } });
    consume(cg, inst, 0, base);
    return dst;
}

fn wordAddress(cg: *CodeGen, ptr: u4, index: u3) Error!void {
    const tmp = try cg.allocate(.none);
    defer cg.regs[tmp] = null;
    try immediateShift(cg, .lshift, tmp, ptr, 0xfe);
    try cg.emit(.{ .move = .{ .dst = 0x10 + @as(u8, index), .src = tmp } });
}

fn address(cg: *CodeGen, ptr: u4, base: ?Ref) Error!void {
    if (base != null and cg.i0_base == base) return;
    try wordAddress(cg, ptr, 0);
    try cg.emit(.nop);
    cg.i0_base = base;
}

pub fn bulk(cg: *CodeGen, inst: Index, tag: Air.Inst.Tag) Error!void {
    cg.i0_base = null;
    const bin = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const dest = typeOf(cg, bin.lhs);
    try checkPointer(cg, dest);
    const array = dest.childType(cg.zcu);
    if (array.zigTypeTag(cg.zcu) != .array or !word(array.childType(cg.zcu)))
        return cg.fail("SHARC bulk operations require a fixed-size word array", .{});
    const count = array.arrayLen(cg.zcu);
    if (count == 0) return;
    const copy = tag == .memcpy;
    if (copy) try checkPointer(cg, typeOf(cg, bin.rhs));
    const undef = if (bin.rhs.toInterned()) |idx| @import("../../Value.zig").fromInterned(idx).isUndef(cg.zcu) else false;
    if (undef and tag == .memset) return;
    const dst = try cg.operand(bin.lhs);
    try wordAddress(cg, dst, 0);
    const value = if (copy or undef) try cg.allocate(.none) else try cg.operand(bin.rhs);
    defer if (copy or undef) {
        cg.regs[value] = null;
    };
    if (copy) {
        const src = try cg.operand(bin.rhs);
        try wordAddress(cg, src, 1);
        consume(cg, inst, 1, src);
    } else if (undef) {
        try cg.emit(.{ .immediate = .{ .reg = value, .value = 0xaaaaaaaa } });
    }
    consume(cg, inst, 0, dst);
    const body: i24 = if (copy) 2 else 1;
    if (count == 1) {
        try cg.emit(.nop);
    } else if (count <= 0xffff) {
        try cg.emit(.{ .counted_loop = .{ .count = @intCast(count), .offset = body } });
    } else {
        const counter = try cg.allocate(.none);
        defer cg.regs[counter] = null;
        try cg.emit(.{ .immediate = .{ .reg = counter, .value = @intCast(count) } });
        try cg.emit(.{ .register_loop = .{ .reg = counter, .offset = body } });
    }
    if (copy) try cg.emit(.{ .displaced = .{ .space = .dm, .direction = .load, .index = 1, .reg = value, .offset = 1, .timing = .post } });
    try cg.emit(.{ .displaced = .{ .space = .dm, .direction = .store, .index = 0, .reg = value, .offset = 1, .timing = .post } });
    if (!copy and !undef) consume(cg, inst, 1, value);
}

fn readWord(cg: *CodeGen, inst: Index) Error!void {
    const dst = try cg.allocate(inst.toRef());
    try cg.emit(.{ .indexed = .{ .direction = .load, .space = .dm, .reg = dst, .index = 0, .offset = 0 } });
    if (cg.live.isUnused(inst)) cg.regs[dst] = null;
}
