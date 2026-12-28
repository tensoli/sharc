const std = @import("std");
const Instruction = @import("instruction.zig").Instruction;
const Air = @import("../../Air.zig");
const InternPool = @import("../../InternPool.zig");
const Zcu = @import("../../Zcu.zig");
const Value = @import("../../Value.zig");
const link = @import("../../link.zig");
const CodeGen = @This();
const memory = @import("memory.zig");
const calls = @import("calls.zig");
const dsp = @import("loops.zig");
const Frame = @import("Frame.zig");
const arithmetic = @import("arithmetic.zig");
pub const Error = link.Error || error{NeedFrame};
const Condition = @FieldType(@FieldType(Instruction, "branch"), "condition");

const Scope = struct {
    parent: ?*Scope,
    inst: Air.Inst.Index,
    start: usize,
    result: ?u4 = null,
    result_slot: ?i32 = null,
    exits: std.ArrayList(usize) = .empty,
};

pub const Mir = struct {
    instructions: std.ArrayList(Instruction) = .empty,
    calls: std.ArrayList(Call) = .empty,
    addresses: std.ArrayList(Address) = .empty,

    pub const Symbol = union(enum) {
        nav: InternPool.Nav.Index,
        constant: InternPool.Index,
    };

    const Address = struct {
        site: usize,
        symbol: Symbol,
        offset: u32,
    };

    const Call = struct {
        site: usize,
        target: InternPool.Nav.Index,
    };

    pub fn deinit(mir: *Mir, gpa: std.mem.Allocator) void {
        mir.instructions.deinit(gpa);
        mir.calls.deinit(gpa);
        mir.addresses.deinit(gpa);
    }
};

air: *const Air,
live: *const Air.Liveness,
zcu: *Zcu,
owner: InternPool.Nav.Index,
regs: [16]?Air.Inst.Ref = @splat(null),
i0_base: ?Air.Inst.Ref = null,
mir: Mir = .{},
scope: ?*Scope = null,
frame: ?Frame = null,

pub fn legalizeFeatures(_: *const std.Target) ?*const Air.Legalize.Features {
    return null;
}

pub fn generate(
    _: *link.File,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    air: *const Air,
    liveness: *const ?Air.Liveness,
) link.Error!Mir {
    var cg: CodeGen = .{
        .air = air,
        .live = &liveness.*.?,
        .zcu = pt.zcu,
        .owner = pt.zcu.funcInfo(func_index).owner_nav,
    };
    errdefer cg.mir.deinit(pt.zcu.gpa);
    cg.body(air.getMainBody()) catch |err| switch (err) {
        error.NeedFrame => {
            var forward = true;
            while (true) {
                cg.mir.deinit(pt.zcu.gpa);
                cg.mir = .{};
                cg.regs = @splat(null);
                cg.frame = .{ .forward_addresses = forward };
                defer cg.frame.?.deinit(pt.zcu.gpa);
                try calls.adjust(&cg, 0);
                cg.body(air.getMainBody()) catch |retry| switch (retry) {
                    error.NeedFrame => {
                        if (!forward or cg.frame.?.bindings.count() == 0)
                            return cg.fail("SHARC frame lowering exhausted scratch registers", .{});
                        forward = false;
                        continue;
                    },
                    else => |e| return e,
                };
                cg.frame.?.finish(&cg);
                break;
            }
        },
        else => |e| return e,
    };
    try @import("schedule.zig").combine(&cg.mir, pt.zcu.gpa);
    const func = pt.zcu.funcInfo(func_index);
    const ty = @import("../../Type.zig").fromInterned(func.ty);
    if (pt.zcu.typeToFunc(ty).?.cc == .sharc_interrupt)
        try @import("interrupt.zig").wrap(&cg);
    return cg.mir;
}

fn body(cg: *CodeGen, instructions: []const Air.Inst.Index) Error!void {
    try cg.lowerRange(instructions, false);
}

pub fn lowerRange(cg: *CodeGen, instructions: []const Air.Inst.Index, fallthrough: bool) Error!void {
    return cg.lowerBody(instructions, fallthrough, null);
}

fn lowerBody(cg: *CodeGen, instructions: []const Air.Inst.Index, fallthrough: bool, exit: ?*Scope) Error!void {
    cg.i0_base = null;
    defer cg.i0_base = null;
    const air = cg.air;
    const args = calls.arguments;
    var arg: usize = 0;
    var skip_until: usize = 0;
    var last_load: ?usize = null;
    for (instructions, 0..) |inst, pos| {
        if (pos < skip_until) continue;
        const tag = air.instructions.items(.tag)[@backingInt(inst)];
        const data = air.instructions.items(.data)[@backingInt(inst)];
        if (pos + 1 < instructions.len and try memory.foldAccess(cg, inst, tag, instructions[pos + 1])) {
            skip_until = pos + 2;
            if (cg.frame) |*frame| try frame.after(cg, instructions[pos + 1]);
            continue;
        }
        if (tag == .alloc and pos + 2 < instructions.len) {
            if (cg.frame) |*frame| {
                if (try frame.bindAddress(cg, instructions[pos..][0..3])) {
                    skip_until = pos + 3;
                    continue;
                }
            }
        }
        switch (tag) {
            .dbg_stmt, .dbg_empty_stmt, .dbg_var_val, .dbg_var_ptr, .dbg_arg_inline => {},
            .assembly => try @import("assembly.zig").lower(cg, air.unwrapAsm(inst)),
            .arg => {
                if (arg == args.len) return cg.fail("SHARC supports up to three register arguments", .{});
                try memory.checkValue(cg, data.arg.ty);
                if (!cg.live.isUnused(inst)) cg.regs[args[arg]] = inst.toRef();
                arg += 1;
            },
            .load => {
                last_load = cg.mir.instructions.items.len;
                try memory.lower(cg, inst, tag);
            },
            .store, .store_safe => {
                try memory.lower(cg, inst, tag);
                if (cg.frame == null and pos >= 2 and last_load != null)
                    memory.foldLocalUpdate(cg, instructions[pos - 2 ..][0..3], last_load.?);
            },
            .alloc, .ptr_cast, .bit_cast, .ptr_add, .ptr_sub, .ptr_elem_ptr, .ptr_elem_val => try memory.lower(cg, inst, tag),
            .bit_cast_safe => try memory.lower(cg, inst, .bit_cast),
            .memcpy, .memset, .memset_safe => try memory.bulk(cg, inst, tag),
            .struct_field_ptr, .struct_field_ptr_index_0, .struct_field_ptr_index_1, .struct_field_ptr_index_2, .struct_field_ptr_index_3 => try memory.fieldPointer(cg, inst, tag),
            .call, .call_never_inline, .call_never_tail => {
                cg.i0_base = null;
                try calls.lower(cg, inst);
            },
            .block, .dbg_inline_block, .loop => {
                if (tag == .loop and cg.frame == null and try dsp.lower(cg, inst)) return;
                try cg.block(inst, tag == .loop);
                if (tag == .loop) return;
            },
            .br => {
                const scope = try cg.findScope(data.br.block_inst);
                if (scope.result) |dst| try cg.move(dst, try cg.operand(data.br.operand));
                if (scope.result_slot) |slot| try calls.stackAccess(cg, try cg.operand(data.br.operand), slot, true);
                if (scope != exit) try scope.exits.append(cg.zcu.gpa, try cg.jump(.always));
                return;
            },
            .repeat => {
                const scope = try cg.findScope(data.repeat.loop_inst);
                try cg.patchJump(try cg.jump(.always), scope.start);
                return;
            },
            .cmp_eq, .cmp_neq, .cmp_lt, .cmp_lte, .cmp_gt, .cmp_gte => {
                if (pos + 1 == instructions.len) return cg.fail("SHARC comparison requires a branch", .{});
                const branch = instructions[pos + 1];
                if (air.instructions.items(.tag)[@backingInt(branch)] != .cond_br or
                    air.unwrapCondBr(branch).condition != inst.toRef() or !cg.live.operandDies(branch, 0))
                    return cg.fail("SHARC comparison must feed an immediate branch", .{});
                const skip_condition = try cg.compare(inst, tag);
                if (cg.frame) |*frame| frame.releaseTemps(cg);
                const paths = air.unwrapCondBr(branch);
                const skip = try cg.jump(skip_condition);
                const saved = cg.regs;
                const deaths = cg.live.getCondBr(branch);
                cg.release(deaths.then_deaths);
                try cg.body(paths.then_body);
                try cg.patchJump(skip, cg.mir.instructions.items.len);
                cg.regs = saved;
                cg.release(deaths.else_deaths);
                try cg.lowerBody(paths.else_body, false, exit);
                return;
            },
            .abs, .neg, .float_from_int, .int_from_float, .not, .trunc, .int_cast => try arithmetic.unary(cg, inst, tag),
            .shl, .shr, .div_trunc, .rem, .div_float_optimized => try arithmetic.binary(cg, inst, tag),
            .div_float => return cg.fail("SHARC f32 division requires optimized float mode", .{}),
            .add, .sub, .mul, .add_optimized, .sub_optimized, .mul_optimized, .add_wrap, .sub_wrap, .mul_wrap, .bit_and, .bit_or, .xor => binary: {
                switch (tag) {
                    .add, .sub, .mul, .add_optimized, .sub_optimized, .mul_optimized => {
                        if (air.typeOfIndex(inst, &cg.zcu.intern_pool).toIntern() != .f32_type)
                            return cg.fail("SHARC non-wrapping arithmetic requires f32", .{});
                    },
                    else => try cg.checkType(inst.toRef()),
                }
                if (cg.live.isUnused(inst)) continue;
                if ((tag == .bit_and or tag == .bit_or or tag == .xor) and try arithmetic.constantBitOp(cg, inst, tag)) break :binary;
                const lhs = try cg.operand(data.bin_op.lhs);
                if ((tag == .add_wrap or tag == .sub_wrap) and cg.integerEquals(data.bin_op.rhs, 1)) {
                    if (cg.live.operandDies(inst, 0) or data.bin_op.lhs.toInterned() != null) cg.regs[lhs] = null;
                    const dst = try cg.allocate(inst.toRef());
                    try cg.emit(.{ .compute = .{ .operation = .{ .unary = .{
                        .op = if (tag == .add_wrap) .inc else .dec,
                        .dst = dst,
                        .x = lhs,
                    } } } });
                    break :binary;
                }
                const rhs = try cg.operand(data.bin_op.rhs);
                if (cg.live.operandDies(inst, 0) or data.bin_op.lhs.toInterned() != null) cg.regs[lhs] = null;
                if (cg.live.operandDies(inst, 1) or data.bin_op.rhs.toInterned() != null) cg.regs[rhs] = null;
                const dst = try cg.allocate(inst.toRef());
                try cg.emit(.{ .compute = .{ .operation = .{ .binary = .{
                    .op = switch (tag) {
                        .add, .add_optimized => .fadd,
                        .sub, .sub_optimized => .fsub,
                        .mul, .mul_optimized => .fmul,
                        .mul_wrap => if (air.typeOfIndex(inst, &cg.zcu.intern_pool).isSignedInt(cg.zcu)) .mul_ssi else .mul_uui,
                        .add_wrap => .add,
                        .sub_wrap => .sub,
                        .bit_and => .bit_and,
                        .bit_or => .bit_or,
                        .xor => .bit_xor,
                        else => unreachable,
                    },
                    .dst = dst,
                    .x = lhs,
                    .y = rhs,
                } } } });
            },
            .ret, .ret_safe => {
                const ty = air.typeOf(data.un_op, &cg.zcu.intern_pool);
                if (ty.toIntern() != .void_type) {
                    try memory.checkValue(cg, ty);
                    try cg.move(0, try cg.operandWithHint(data.un_op, 0));
                }
                if (cg.frame) |*frame| try frame.restore(cg);
                try cg.emit(.{ .ret = .{ .kind = .rts } });
                return;
            },
            else => return cg.fail("unsupported SHARC AIR instruction: {t}", .{tag}),
        }
        if (cg.frame) |*frame| try frame.after(cg, inst);
    }
    if (!fallthrough) return cg.fail("SHARC requires a terminating control transfer", .{});
}

fn block(cg: *CodeGen, inst: Air.Inst.Index, is_loop: bool) Error!void {
    const contents: Air.UnwrappedBlock = if (cg.air.instructions.items(.tag)[@backingInt(inst)] == .dbg_inline_block) blk: {
        const debug = cg.air.unwrapDbgBlock(inst);
        break :blk .{ .body = debug.body, .ty = debug.ty };
    } else cg.air.unwrapBlock(inst);
    var scope: Scope = .{ .parent = cg.scope, .inst = inst, .start = cg.mir.instructions.items.len };
    defer scope.exits.deinit(cg.zcu.gpa);
    if (!is_loop and !cg.live.isUnused(inst) and contents.ty.hasRuntimeBits(cg.zcu)) {
        try memory.checkValue(cg, contents.ty);
        if (cg.frame) |*frame| {
            scope.result_slot = try frame.reserve(cg, inst.toRef(), 4);
        } else scope.result = try cg.allocate(inst.toRef());
    }
    const saved = cg.regs;
    cg.scope = &scope;
    defer cg.scope = scope.parent;
    try cg.lowerBody(contents.body, false, &scope);
    for (scope.exits.items) |site| try cg.patchJump(site, cg.mir.instructions.items.len);
    cg.regs = saved;
    if (!is_loop) cg.release(cg.live.getBlock(inst).deaths);
}

fn release(cg: *CodeGen, deaths: []const Air.Inst.Index) void {
    for (deaths) |dead| {
        for (&cg.regs) |*held| {
            if (held.* == dead.toRef()) held.* = null;
        }
    }
}

fn findScope(cg: *CodeGen, inst: Air.Inst.Index) link.Error!*Scope {
    var cursor = cg.scope;
    while (cursor) |scope| : (cursor = scope.parent) {
        if (scope.inst == inst) return scope;
    }
    return cg.fail("unknown SHARC branch target", .{});
}

pub fn jump(cg: *CodeGen, condition: Condition) link.Error!usize {
    const site = cg.mir.instructions.items.len;
    try cg.emit(.{ .branch = .{ .kind = .jump, .condition = condition, .target = .{ .relative = 0 } } });
    return site;
}

pub fn patchJump(cg: *CodeGen, site: usize, target: usize) link.Error!void {
    const delta = @as(i64, @intCast(target)) - @as(i64, @intCast(site));
    cg.mir.instructions.items[site].branch.target.relative = std.math.cast(i24, delta) orelse
        return cg.fail("SHARC branch exceeds signed 24-bit displacement", .{});
}

pub fn move(cg: *CodeGen, dst: u4, src: u4) link.Error!void {
    if (src != dst) try cg.emit(.{ .move = .{ .dst = dst, .src = src } });
}

fn integerEquals(cg: *CodeGen, ref: Air.Inst.Ref, expected: i64) bool {
    const value = Value.fromInterned(ref.toInterned() orelse return false);
    return !value.isUndef(cg.zcu) and value.toSignedInt(cg.zcu) == expected;
}

fn compare(cg: *CodeGen, inst: Air.Inst.Index, tag: Air.Inst.Tag) Error!Condition {
    const operands = cg.air.instructions.items(.data)[@backingInt(inst)].bin_op;
    const ty = cg.air.typeOf(operands.lhs, &cg.zcu.intern_pool);
    const floating = ty.toIntern() == .f32_type;
    if (!floating) {
        try cg.checkType(operands.lhs);
        try cg.checkType(operands.rhs);
    }
    const lhs = try cg.operand(operands.lhs);
    if (!floating and (tag == .cmp_eq or tag == .cmp_neq) and cg.integerEquals(operands.rhs, 0)) {
        if (cg.live.operandDies(inst, 0) or operands.lhs.toInterned() != null) cg.regs[lhs] = null;
        const tmp = try cg.allocate(.none);
        defer cg.regs[tmp] = null;
        try cg.emit(.{ .compute = .{ .operation = .{ .unary = .{ .op = .pass, .dst = tmp, .x = lhs } } } });
        return if (tag == .cmp_eq) .ne else .eq;
    }
    const rhs = try cg.operand(operands.rhs);
    if (cg.live.operandDies(inst, 0) or operands.lhs.toInterned() != null) cg.regs[lhs] = null;
    if (cg.live.operandDies(inst, 1) or operands.rhs.toInterned() != null) cg.regs[rhs] = null;
    if (!floating and ty.isUnsignedInt(cg.zcu) and tag != .cmp_eq and tag != .cmp_neq) {
        const swap = tag == .cmp_gt or tag == .cmp_lte;
        const tmp = try cg.allocate(.none);
        defer cg.regs[tmp] = null;
        try cg.emit(.{ .compute = .{ .operation = .{ .binary = .{
            .op = .sub,
            .dst = tmp,
            .x = if (swap) rhs else lhs,
            .y = if (swap) lhs else rhs,
        } } } });
        return if (tag == .cmp_lt or tag == .cmp_gt) .ac else .not_ac;
    }
    const swap = floating and (tag == .cmp_gt or tag == .cmp_gte);
    try cg.emit(.{ .compute = .{ .operation = .{ .compare = .{
        .float = floating,
        .x = if (swap) rhs else lhs,
        .y = if (swap) lhs else rhs,
    } } } });
    return switch (tag) {
        .cmp_eq => .ne,
        .cmp_neq => .eq,
        .cmp_lt => .ge,
        .cmp_lte => .gt,
        .cmp_gt => if (swap) .ge else .le,
        .cmp_gte => if (swap) .gt else .lt,
        else => unreachable,
    };
}

pub fn checkType(cg: *CodeGen, ref: Air.Inst.Ref) link.Error!void {
    const ty = cg.air.typeOf(ref, &cg.zcu.intern_pool);
    switch (ty.toIntern()) {
        .u32_type, .i32_type, .usize_type => {},
        else => return cg.fail("SHARC requires 32-bit integer operands", .{}),
    }
}

fn dataAddress(cg: *CodeGen, ptr: InternPool.Key.Ptr) link.Error!u32 {
    if (ptr.base_addr == .int) return @intCast(ptr.byte_offset);
    const symbol: Mir.Symbol = switch (ptr.base_addr) {
        .nav => |nav| .{ .nav = nav },
        .uav => |uav| blk: {
            const ty = @import("../../Type.zig").fromInterned(uav.orig_ty);
            if ((ty.ptrAlignment(cg.zcu).toByteUnits() orelse 4) > 4)
                return cg.fail("SHARC constants require at most four-byte alignment", .{});
            break :blk .{ .constant = uav.val };
        },
        else => return cg.fail("unsupported SHARC global pointer", .{}),
    };
    try cg.mir.addresses.append(cg.zcu.gpa, .{
        .site = cg.mir.instructions.items.len,
        .symbol = symbol,
        .offset = @truncate(ptr.byte_offset),
    });
    return 0;
}

pub fn operand(cg: *CodeGen, ref: Air.Inst.Ref) Error!u4 {
    return cg.operandWithHint(ref, null);
}

pub fn operandWithHint(cg: *CodeGen, ref: Air.Inst.Ref, preferred: ?u4) Error!u4 {
    if (memory.isLocal(cg, ref)) return error.NeedFrame;
    for (cg.regs, 0..) |held, i| if (held == ref) return @intCast(i);
    if (cg.frame) |*frame| {
        if (frame.bindings.contains(ref)) return error.NeedFrame;
        if (frame.slots.get(ref)) |slot| return frame.reload(cg, ref, slot);
    }
    const index = ref.toInterned() orelse return cg.fail("unavailable SHARC operand", .{});
    const value = Value.fromInterned(index);
    if (value.isUndef(cg.zcu)) return cg.fail("undefined SHARC operand", .{});
    const dst = if (preferred != null and cg.regs[preferred.?] == null) blk: {
        cg.regs[preferred.?] = ref;
        break :blk preferred.?;
    } else try cg.allocate(ref);
    const bits: u32 = switch (cg.zcu.intern_pool.indexToKey(index)) {
        .ptr => |ptr| try cg.dataAddress(ptr),
        .int => @truncate(@as(u64, @bitCast(value.toSignedInt(cg.zcu)))),
        .float => @bitCast(value.toFloat(f32, cg.zcu)),
        else => return cg.fail("unsupported SHARC constant", .{}),
    };
    try cg.emit(.{ .immediate = .{ .reg = dst, .value = bits } });
    return dst;
}

pub fn allocate(cg: *CodeGen, ref: Air.Inst.Ref) Error!u4 {
    for (&cg.regs, 0..) |*held, i| {
        if (held.* == null) {
            held.* = ref;
            return @intCast(i);
        }
    }
    return error.NeedFrame;
}

pub fn emit(cg: *CodeGen, inst: Instruction) link.Error!void {
    try cg.mir.instructions.append(cg.zcu.gpa, inst);
}

pub fn fail(cg: *CodeGen, comptime fmt: []const u8, args: anytype) link.Error {
    return cg.zcu.codegenFail(cg.owner, fmt, args);
}
