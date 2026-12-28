const std = @import("std");
const Instruction = @import("instruction.zig").Instruction;
const CodeGen = @import("CodeGen.zig");
const Air = @import("../../Air.zig");
const Value = @import("../../Value.zig");
const Error = CodeGen.Error;
const memory = @import("memory.zig");
const Index = Air.Inst.Index;
const Ref = Air.Inst.Ref;

const Stream = struct {
    start: usize,
    transfer: usize,
    base: Ref,
};

const Plan = struct {
    counter: Ref,
    limit: Ref,
    stride: u32,
    body: []const Index,
    exit: []const Index,
    streams: [4]Stream = undefined,
    len: usize = 0,
};

fn tag(air: *const Air, inst: Index) Air.Inst.Tag {
    return air.instructions.items(.tag)[@backingInt(inst)];
}

fn data(air: *const Air, inst: Index) Air.Inst.Data {
    return air.instructions.items(.data)[@backingInt(inst)];
}

fn store(air: *const Air, inst: Index) bool {
    return tag(air, inst) == .store or tag(air, inst) == .store_safe;
}

fn unsigned(cg: *CodeGen, ref: Ref) bool {
    return switch (cg.air.typeOf(ref, &cg.zcu.intern_pool).toIntern()) {
        .u32_type, .usize_type => true,
        else => false,
    };
}

fn match(cg: *CodeGen, inst: Index) Error!?Plan {
    const air = cg.air;
    const loop = air.unwrapBlock(inst).body;
    if (loop.len != 2 or tag(air, loop[0]) != .block or tag(air, loop[1]) != .repeat or
        data(air, loop[1]).repeat.loop_inst != inst or !cg.live.isUnused(loop[0])) return null;
    const header = air.unwrapBlock(loop[0]).body;
    if (header.len < 3 or header.len > 5 or tag(air, header[0]) != .load) return null;
    const counter = data(air, header[0]).ty_op.operand;
    if (!memory.isLocal(cg, counter) or !unsigned(cg, header[0].toRef())) return null;
    const cmp = header[header.len - 2];
    const branch = header[header.len - 1];
    if (tag(air, cmp) != .cmp_lt or tag(air, branch) != .cond_br) return null;
    const paths = air.unwrapCondBr(branch);
    if (paths.condition != cmp.toRef() or paths.else_body.len != 1 or tag(air, paths.else_body[0]) != .br)
        return null;
    if (data(air, paths.else_body[0]).br.operand != .void_value) return null;
    const operands = data(air, cmp).bin_op;
    var lhs = operands.lhs;
    var limit = operands.rhs;
    for (header[1 .. header.len - 2]) |cast| {
        if (tag(air, cast) != .bit_cast or !unsigned(cg, cast.toRef())) return null;
        const src = data(air, cast).ty_op.operand;
        if (cast.toRef() == lhs) lhs = src else if (cast.toRef() == limit) limit = src else return null;
    }
    if (lhs != header[0].toRef() or !unsigned(cg, limit) or
        tag(air, limit.toIndex() orelse return null) != .arg) return null;

    const body = paths.then_body;
    if (body.len < 5) return null;
    const tail = body[body.len - 4 ..];
    if (tag(air, tail[0]) != .load or data(air, tail[0]).ty_op.operand != counter or
        tag(air, tail[1]) != .add_wrap or !store(air, tail[2]) or tag(air, tail[3]) != .br or
        data(air, tail[3]).br.block_inst != loop[0]) return null;
    const inc = data(air, tail[1]).bin_op;
    const write = data(air, tail[2]).bin_op;
    if (inc.lhs != tail[0].toRef() or write.lhs != counter or write.rhs != tail[1].toRef()) return null;
    const step = Value.fromInterned(inc.rhs.toInterned() orelse return null);
    if (step.isUndef(cg.zcu)) return null;
    const stride = std.math.cast(u32, step.getUnsignedInt(cg.zcu) orelse return null) orelse return null;
    if (stride == 0 or !std.math.isPowerOfTwo(stride) or stride > 0x10000) return null;

    var plan: Plan = .{ .counter = counter, .limit = limit, .stride = stride, .body = body[0 .. body.len - 4], .exit = paths.else_body };
    if (plan.body.len == 1 and stride == 1) {
        const op = plan.body[0];
        switch (tag(air, op)) {
            .assembly => if (@import("assembly.zig").isNop(air.unwrapAsm(op))) return plan,
            .call, .call_never_inline, .call_never_tail => {
                if (try @import("intrinsics.zig").decode(cg, op)) |intrinsic| {
                    if (intrinsic == .nop) return plan;
                }
            },
            else => {},
        }
    }
    if (body.len < 8) return null;
    var pos: usize = 0;
    while (pos < plan.body.len) : (pos += 1) {
        const idx = plan.body[pos];
        switch (tag(air, idx)) {
            .load => {
                const ptr = data(air, idx).ty_op.operand;
                if (!memory.isLocal(cg, ptr)) return null;
                if (ptr != counter) continue;
                if (plan.len == plan.streams.len) return null;
                const stream = matchStream(cg, plan.body, pos) orelse return null;
                plan.streams[plan.len] = stream;
                plan.len += 1;
                pos = stream.transfer;
            },
            .store, .store_safe => {
                const dest = data(air, idx).bin_op.lhs;
                if (!memory.isLocal(cg, dest) or dest == counter or
                    air.typeOf(dest, &cg.zcu.intern_pool).childType(cg.zcu).ptrSizeOrNull(cg.zcu) != null)
                    return null;
            },
            .add, .sub, .mul, .bit_and, .bit_or, .xor, .add_wrap, .sub_wrap, .abs, .neg, .float_from_int, .bit_cast => {},
            else => return null,
        }
    }
    if (plan.len == 0) return null;
    return plan;
}

fn matchStream(cg: *CodeGen, body: []const Index, start: usize) ?Stream {
    const air = cg.air;
    var index = body[start];
    var pos = start + 1;
    if (pos < body.len and tag(air, body[pos]) == .bit_cast) {
        const cast = body[pos];
        if (data(air, cast).ty_op.operand != index.toRef() or !unsigned(cg, cast.toRef()) or
            !cg.live.operandDies(cast, 0)) return null;
        index = cast;
        pos += 1;
    }
    if (pos + 3 > body.len) return null;
    const base = body[pos];
    const elem = body[pos + 1];
    const access = body[pos + 2];
    if (tag(air, base) != .load or tag(air, elem) != .ptr_elem_ptr) return null;
    const ptr = data(air, base).ty_op.operand;
    if (!memory.isLocal(cg, ptr)) return null;
    const bin = air.extraData(Air.Bin, data(air, elem).ty_pl.payload).data;
    if (bin.lhs != base.toRef() or bin.rhs != index.toRef() or
        !cg.live.operandDies(elem, 0) or !cg.live.operandDies(elem, 1)) return null;
    if (tag(air, access) == .load) {
        if (data(air, access).ty_op.operand != elem.toRef()) return null;
    } else if (!store(air, access) or data(air, access).bin_op.lhs != elem.toRef()) return null;
    if (!cg.live.operandDies(access, 0)) return null;
    return .{ .start = start, .transfer = pos + 2, .base = ptr };
}

fn startsAtZero(cg: *CodeGen, counter: u4) bool {
    var scope = cg.scope;
    while (scope) |s| : (scope = s.parent) {
        if (tag(cg.air, s.inst) == .loop) return false;
    }
    if (cg.mir.addresses.items.len != 0) return false;
    var zero: [16]bool = @splat(false);
    for (cg.mir.instructions.items) |inst| switch (inst) {
        .immediate => |m| {
            if (m.reg < 16) zero[m.reg] = m.value == 0;
        },
        .move => |m| {
            if (m.compute != .none or m.condition != .always) return false;
            if (m.dst < 16) zero[m.dst] = m.src < 16 and zero[m.src];
        },
        else => return false,
    };
    return zero[counter];
}

pub fn lower(cg: *CodeGen, inst: Index) Error!bool {
    const plan = try match(cg, inst) orelse return false;
    const saved = cg.regs;
    if (std.mem.countScalar(?Ref, &saved, null) < 2) return false;
    const counter = try memory.local(cg, plan.counter);
    const limit = try cg.operand(plan.limit);
    const x = try cg.allocate(.none);
    const y = try cg.allocate(.none);
    const zero = startsAtZero(cg, counter);
    if (zero) {
        try cg.emit(.{ .compute = .{ .operation = .{ .compare = .{ .x = counter, .y = limit } } } });
    } else {
        try cg.emit(.{ .compute = .{ .operation = .{ .binary = .{ .op = .sub, .dst = x, .x = counter, .y = limit } } } });
    }
    const skip = try cg.jump(if (zero) .eq else .ac);
    if (plan.len != 0) {
        try cg.emit(.{ .immediate = .{ .reg = 0x20, .value = plan.stride } });
    }
    for (plan.streams[0..plan.len], 1..) |stream, i| {
        const base = try memory.local(cg, stream.base);
        try cg.emit(.{ .shift_immediate = .{ .shift = .{ .op = .lshift, .dst = x, .x = base, .immediate = 0xfe } } });
        if (!zero) try cg.emit(.{ .compute = .{ .operation = .{ .binary = .{ .op = .add, .dst = x, .x = x, .y = counter } } } });
        try cg.emit(.{ .move = .{ .dst = @intCast(16 + i), .src = x } });
    }
    if (!zero) try cg.emit(.{ .compute = .{ .operation = .{ .binary = .{ .op = .sub, .dst = y, .x = limit, .y = counter } } } });
    var count = if (zero) limit else y;
    if (plan.stride == 1) {
        try cg.move(counter, limit);
    } else {
        const shift: u8 = @ctz(plan.stride);
        try cg.emit(.{ .compute = .{ .operation = .{ .unary = .{ .op = .dec, .dst = y, .x = count } } } });
        try cg.emit(.{ .shift_immediate = .{ .shift = .{ .op = .lshift, .dst = y, .x = y, .immediate = @as(u8, 0 -% shift) } } });
        try cg.emit(.{ .compute = .{ .operation = .{ .unary = .{ .op = .inc, .dst = y, .x = y } } } });
        try cg.emit(.{ .shift_immediate = .{ .shift = .{ .op = .lshift, .dst = x, .x = y, .immediate = shift } } });
        try cg.emit(.{ .compute = .{ .operation = .{ .binary = .{ .op = .add, .dst = counter, .x = counter, .y = x } } } });
        count = y;
    }
    const site = cg.mir.instructions.items.len;
    const address_count = cg.mir.addresses.items.len;
    try cg.emit(.{ .register_loop = .{ .reg = count, .offset = 0 } });
    cg.regs = saved;

    var pos: usize = 0;
    for (plan.streams[0..plan.len], 1..) |stream, i| {
        try cg.lowerRange(plan.body[pos..stream.start], true);
        const access = plan.body[stream.transfer];
        const writing = store(cg.air, access);
        const value = if (writing) data(cg.air, access).bin_op.rhs else access.toRef();
        const reg = if (writing) try cg.operand(value) else try cg.allocate(value);
        try cg.emit(.{ .indirect = .{
            .space = .dm,
            .direction = if (writing) .store else .load,
            .reg = reg,
            .index = @intCast(i),
            .modifier = 0,
            .timing = .post,
        } });
        if (if (writing) cg.live.operandDies(access, 1) or value.toInterned() != null else cg.live.isUnused(access))
            cg.regs[reg] = null;
        pos = stream.transfer + 1;
    }
    try cg.lowerRange(plan.body[pos..], true);
    const body = cg.mir.instructions.items[site + 1 ..];
    const scheduled = if (cg.mir.addresses.items.len == address_count) schedule(foldAccumulator(body, saved)) else body.len;
    cg.mir.instructions.items.len = site + 1 + scheduled;
    if (plan.len == 0) {
        cg.mir.instructions.items[site].register_loop.offset = 1;
    } else if (!try pipelineDot(cg, site, saved, count)) {
        while (cg.mir.instructions.items.len - site <= 3) try cg.emit(.nop);
        cg.mir.instructions.items[site].register_loop.offset = std.math.cast(i24, cg.mir.instructions.items.len - site - 1) orelse
            return cg.fail("SHARC hardware loop exceeds signed 24-bit displacement", .{});
    }
    cg.regs = saved;
    try cg.patchJump(skip, cg.mir.instructions.items.len);
    try cg.lowerRange(plan.exit, false);
    return true;
}

fn pipelineDot(cg: *CodeGen, site: usize, live: [16]?Ref, count: u4) Error!bool {
    const body = cg.mir.instructions.items[site + 1 ..];
    if (body.len != 4 or body[0] != .indirect or body[1] != .indirect or
        body[2] != .compute or body[3] != .compute) return false;
    const a = body[0];
    const b = body[1];
    for (body[0..2]) |inst| {
        const m = inst.indirect;
        if (m.direction != .load or m.compute != .none or m.condition != .always or
            m.reg >= 16 or live[m.reg] != null) return false;
    }
    for (body[2..]) |inst| {
        if (inst.compute.condition != .always or inst.compute.operation != .binary) return false;
    }
    var multiply = body[2];
    var accumulate = body[3];
    const mul = &multiply.compute.operation.binary;
    const add = &accumulate.compute.operation.binary;
    if (mul.op != .fmul or mul.x != a.indirect.reg or mul.y != b.indirect.reg or
        mul.x == mul.y or live[mul.dst] != null or add.op != .fadd or
        add.x != add.dst or live[add.dst] == null or add.y != mul.dst) return false;
    const product: u4 = for (live, 0..) |held, i| {
        if (held == null and i != mul.x and i != mul.y) break @intCast(i);
    } else return false;
    mul.dst = product;
    add.y = product;
    var next_b = b;
    next_b.indirect.compute = accumulate.compute.operation;
    cg.mir.instructions.items.len = site;
    try cg.emit(.{ .compute = .{ .operation = .{ .unary = .{ .op = .dec, .dst = product, .x = count } } } });
    try cg.emit(a);
    try cg.emit(b);
    const last = try cg.jump(.eq);
    try cg.emit(.{ .register_loop = .{ .reg = product, .offset = 3 } });
    try cg.emit(multiply);
    try cg.emit(a);
    try cg.emit(next_b);
    try cg.patchJump(last, cg.mir.instructions.items.len);
    try cg.emit(multiply);
    try cg.emit(accumulate);
    return true;
}

fn foldAccumulator(body: []Instruction, live: [16]?Ref) []Instruction {
    if (body.len < 3 or body[body.len - 1] != .move or body[body.len - 2] != .compute) return body;
    const write = body[body.len - 1].move;
    const compute = body[body.len - 2].compute;
    if (write.dst >= 16 or write.src >= 16 or write.condition != .always or write.compute != .none or
        compute.condition != .always or compute.operation != .binary or compute.operation.binary.dst != write.src)
        return body;
    const acc: u4 = @intCast(write.dst);
    if (live[acc] == null or live[write.src] != null) return body;
    var i = body.len - 2;
    while (i > 0) {
        i -= 1;
        if (body[i] != .move) continue;
        const read = body[i].move;
        if (read.src != acc or read.dst >= 16 or read.compute != .none or read.condition != .always or
            live[read.dst] != null) return body;
        const tmp: u4 = @intCast(read.dst);
        var op = compute.operation.binary;
        if (op.x != tmp and op.y != tmp) return body;
        for (body[i + 1 .. body.len - 2]) |inst| {
            switch (inst) {
                .indirect => |m| if (m.reg == acc or m.reg == tmp or m.compute != .none) return body,
                .compute => |c| {
                    if (c.operation != .binary) return body;
                    const b = c.operation.binary;
                    if (b.dst == acc or b.dst == tmp or b.x == tmp or b.y == tmp) return body;
                },
                else => return body,
            }
        }
        if (op.x == tmp) op.x = acc;
        if (op.y == tmp) op.y = acc;
        op.dst = acc;
        std.mem.copyForwards(Instruction, body[i .. body.len - 3], body[i + 1 .. body.len - 2]);
        body[body.len - 3] = .{ .compute = .{ .operation = .{ .binary = op } } };
        return body[0 .. body.len - 2];
    }
    return body;
}

fn schedule(body: []Instruction) usize {
    var n: usize = 0;
    for (body) |inst| {
        if (n > 0 and body[n - 1] == .indirect and inst == .compute and
            inst.compute.condition == .always and inst.compute.operation == .binary)
        {
            const transfer = &body[n - 1].indirect;
            const op = inst.compute.operation.binary;
            const reads_load = transfer.direction == .load and
                (transfer.reg == op.x or transfer.reg == op.y or transfer.reg == op.dst);
            if (transfer.compute == .none and transfer.condition == .always and !reads_load) {
                transfer.compute = inst.compute.operation;
                continue;
            }
        }
        body[n] = inst;
        n += 1;
    }
    return n;
}
