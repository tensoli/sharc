const std = @import("std");
const CodeGen = @import("CodeGen.zig");
const Air = @import("../../Air.zig");
const Value = @import("../../Value.zig");
const Error = CodeGen.Error;
const memory = @import("memory.zig");

pub const arguments = [_]u4{ 4, 8, 12 };
const stack_index = 7;

fn placeArguments(cg: *CodeGen, sources: []u4) Error!void {
    for (sources, 0..) |src, i| {
        const dst = arguments[i];
        if (src == dst) continue;
        const remaining = sources[i + 1 ..];
        if (std.mem.indexOfScalar(u4, remaining, dst) != null) {
            const scratch: u4 = for (0..4) |j| {
                const reg: u4 = @intCast(j);
                if (std.mem.indexOfScalar(u4, sources[i..], reg) == null) break reg;
            } else unreachable;
            try cg.move(scratch, dst);
            for (remaining) |*next| {
                if (next.* == dst) next.* = scratch;
            }
        }
        try cg.move(dst, src);
    }
}

pub fn lower(cg: *CodeGen, inst: Air.Inst.Index) Error!void {
    if (try @import("intrinsics.zig").decode(cg, inst)) |instruction| return cg.emit(instruction);
    const call = cg.air.unwrapCall(inst);
    const callee = call.callee.toInterned() orelse return cg.fail("SHARC requires a direct call", .{});
    const target = Value.fromInterned(callee).pointerNav(cg.zcu) orelse
        return cg.fail("SHARC requires a known function", .{});
    if (cg.zcu.navValue(target).getFunction(cg.zcu) == null and cg.zcu.getTarget().ofmt != .elf)
        return cg.fail("SHARC raw output cannot resolve external calls", .{});
    if (call.args.len > arguments.len) return cg.fail("SHARC supports up to three register arguments", .{});
    var sources: [arguments.len]u4 = undefined;
    for (call.args, 0..) |arg, i| {
        try memory.checkValue(cg, cg.air.typeOf(arg, &cg.zcu.intern_pool));
        sources[i] = try cg.operandWithHint(arg, arguments[i]);
    }

    var deaths = cg.live.iterateBigTomb(inst);
    _ = deaths.feed();
    for (call.args, 0..) |arg, i| {
        if (deaths.feed() or arg.toInterned() != null) cg.regs[sources[i]] = null;
    }
    if (cg.frame) |*frame| frame.releaseTemps(cg);
    var offsets: [16]i32 = undefined;
    var words: i32 = 0;
    for (cg.regs, 0..) |held, i| {
        if (held == null) continue;
        offsets[i] = -words;
        words += 1;
    }
    if (words != 0) try adjust(cg, -words);
    for (cg.regs, 0..) |held, i| {
        if (held == null) continue;
        offsets[i] += words;
        try stackAccess(cg, @intCast(i), offsets[i], true);
    }

    try placeArguments(cg, sources[0..call.args.len]);
    try cg.mir.calls.append(cg.zcu.gpa, .{ .site = cg.mir.instructions.items.len, .target = target });
    try cg.emit(.{ .branch = .{ .kind = .call, .target = .{ .relative = 0 } } });

    const restore = cg.regs;
    const result = cg.air.typeOfIndex(inst, &cg.zcu.intern_pool);
    if (result.toIntern() != .void_type) {
        try memory.checkValue(cg, result);
        if (!cg.live.isUnused(inst)) try cg.move(try cg.allocate(inst.toRef()), 0);
    }
    for (restore, 0..) |held, i| {
        if (held != null) try stackAccess(cg, @intCast(i), offsets[i], false);
    }
    if (words != 0) try adjust(cg, words);
}

pub fn stackAccess(cg: *CodeGen, reg: u4, offset: i32, store: bool) @import("../../link.zig").Error!void {
    try cg.emit(.{ .indexed = .{
        .direction = if (store) .store else .load,
        .space = .dm,
        .reg = reg,
        .index = stack_index,
        .offset = offset,
    } });
}

pub fn adjust(cg: *CodeGen, offset: i32) @import("../../link.zig").Error!void {
    try cg.emit(.{ .modify = .{ .index = stack_index, .offset = offset } });
    try cg.emit(.nop);
}
