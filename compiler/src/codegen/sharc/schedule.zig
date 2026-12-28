const std = @import("std");
const Instruction = @import("instruction.zig").Instruction;
const Mir = @import("CodeGen.zig").Mir;

fn pair(a: Instruction, b: Instruction) ?Instruction {
    const first = a == .compute;
    const calc = if (first) a.compute else if (b == .compute) b.compute else return null;
    if (calc.condition != .always) return null;
    const op = calc.operation;
    const dst: ?u4 = switch (op) {
        .binary => |v| v.dst,
        .unary => |v| v.dst,
        .compare => null,
        else => return null,
    };
    const transfer = if (first) b else a;
    var src: ?u4 = null;
    var out: ?u4 = null;
    var result: Instruction = undefined;
    switch (transfer) {
        .move => |m| {
            if (m.condition != .always or m.compute != .none or m.src >= 16 or m.dst >= 16) return null;
            src = @intCast(m.src);
            out = @intCast(m.dst);
            result = .{ .move = .{ .src = m.src, .dst = m.dst, .compute = op } };
        },
        .indexed => |i| {
            if (i.space != .dm or i.reg >= 16) return null;
            const reg: u4 = @intCast(i.reg);
            if (i.direction == .load) out = reg else src = reg;
            result = .{ .displaced = .{
                .space = .dm,
                .index = i.index,
                .reg = reg,
                .direction = i.direction,
                .offset = std.math.cast(i6, i.offset) orelse return null,
                .timing = .pre,
                .compute = op,
            } };
        },
        else => return null,
    }
    if (dst != null and (dst == out or (first and dst == src))) return null;
    if (!first and out != null) {
        const reads = switch (op) {
            .binary => |v| v.x == out or v.y == out,
            .unary => |v| v.x == out,
            .compare => |v| v.x == out or v.y == out,
            else => unreachable,
        };
        if (reads) return null;
    }
    return result;
}

fn target(site: usize, delta: i24) usize {
    return @intCast(@as(i64, @intCast(site)) + delta);
}

pub fn combine(mir: *Mir, gpa: std.mem.Allocator) !void {
    const code = mir.instructions.items;
    const boundary = try gpa.alloc(bool, code.len + 1);
    defer gpa.free(boundary);
    @memset(boundary, false);
    for (code, 0..) |inst, pc| switch (inst) {
        .branch => |br| if (br.kind == .jump) {
            boundary[target(pc, br.target.relative)] = true;
        },
        inline .register_loop, .counted_loop => |loop| {
            const end = target(pc, loop.offset);
            @memset(boundary[pc .. end + 2], true);
        },
        else => {},
    };
    const map = try gpa.alloc(usize, code.len + 1);
    defer gpa.free(map);
    var n: usize = 0;
    for (code, 0..) |inst, pc| {
        map[pc] = n;
        if (inst == .branch and inst.branch.kind == .jump and inst.branch.condition == .always and
            inst.branch.target.relative == 1 and !inst.branch.delayed and !inst.branch.loop_abort) continue;
        if (n != 0 and !boundary[pc]) {
            if (pair(code[n - 1], inst)) |merged| {
                code[n - 1] = merged;
                continue;
            }
        }
        code[n] = inst;
        n += 1;
    }
    map[code.len] = n;
    for (0..code.len) |pc| {
        if (map[pc] == map[pc + 1]) continue;
        const inst = &code[map[pc]];
        if (inst.* != .branch or inst.branch.kind != .jump) continue;
        const delta = &inst.branch.target.relative;
        delta.* = @intCast(@as(i64, @intCast(map[target(pc, delta.*)])) - @as(i64, @intCast(map[pc])));
    }
    for (mir.calls.items) |*call| call.site = map[call.site];
    for (mir.addresses.items) |*addr| addr.site = map[addr.site];
    mir.instructions.items.len = n;
}
