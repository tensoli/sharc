const std = @import("std");
const isa = @import("instruction.zig");
const alu = @import("compute_text.zig");
const Writer = std.Io.Writer;
const Space = @FieldType(@FieldType(isa.Instruction, "direct"), "space");

fn reg(w: *Writer, id: u8) !void {
    if (id < 80) return w.print("{c}{d}", .{ "RIMLB"[id >> 4], id & 15 });
    const name: []const u8 = switch (id) {
        0x63 => "PC",
        0x64 => "PCSTK",
        0x65 => "PCSTKP",
        0x66 => "LADDR",
        0x67 => "CURLCNTR",
        0x68 => "LCNTR",
        0x70 => "USTAT1",
        0x71 => "USTAT2",
        0x79 => "IRPTL",
        0x7a => "MODE2",
        0x7b => "MODE1",
        0x7c => "ASTAT",
        0x7d => "IMASK",
        0x7e => "STKY",
        0x7f => "IMASKP",
        else => return w.print("U{X:0>2}", .{id}),
    };
    try w.writeAll(name);
}

fn condition(w: *Writer, cond: isa.Condition) !void {
    var name: []const u8 = @tagName(cond);
    if (std.mem.startsWith(u8, name, "not_")) {
        try w.writeByte('!');
        name = name[4..];
    }
    for (name) |ch| try w.writeByte(std.ascii.toUpper(ch));
}

fn bank(space: Space) u8 {
    return if (space == .pm) 8 else 0;
}

fn memory(w: *Writer, space: Space, a: anytype) !void {
    const T = @TypeOf(a);
    const b = bank(space);
    if (a.direction == .load) {
        try reg(w, a.reg);
        try w.writeAll(" = ");
    }
    try w.writeAll(if (space == .pm) "PM" else "DM");
    if (@hasField(T, "address")) {
        try w.print("[0x{x}]", .{a.address});
    } else if (@hasField(T, "offset") and !@hasField(T, "timing")) {
        try w.print("[I{d}{s}{d}]", .{ b + a.index, if (a.offset >= 0) "+" else "", a.offset });
    } else {
        const post = !@hasField(T, "timing") or a.timing == .post;
        try w.writeByte('(');
        if (post) try w.print("I{d}, ", .{b + a.index});
        if (@hasField(T, "offset")) try w.print("{d}", .{a.offset}) else try w.print("M{d}", .{b + a.modifier});
        if (!post) try w.print(", I{d}", .{b + a.index});
        try w.writeByte(')');
    }
    if (a.direction == .store) {
        try w.writeAll(" = ");
        try reg(w, a.reg);
    }
}

fn relative(pc: u24, offset: i24) u24 {
    return pc +% @as(u24, @bitCast(offset));
}

fn flags(w: *Writer, a: anytype) !void {
    if (a.delayed) try w.writeAll(" (DB)");
    if (@hasField(@TypeOf(a), "loop_abort") and a.loop_abort) try w.writeAll(" (LA)");
    if (@hasField(@TypeOf(a), "loop_reentry") and a.loop_reentry) try w.writeAll(" (LR)");
}

fn branch(w: *Writer, pc: u24, a: isa.ComputeBranch) !void {
    if (a.target != .rts and a.target != .rti) try w.writeAll(if (a.call) "CALL " else "JUMP ");
    switch (a.target) {
        .rts => try w.writeAll("RTS"),
        .rti => try w.writeAll("RTI"),
        .relative => |off| try w.print("0x{x}", .{relative(pc, off)}),
        .indirect => |t| try w.print("(M{d}, I{d})", .{ @as(u8, 8) + t.modifier, @as(u8, 8) + t.index }),
    }
    try flags(w, a);
    if (a.compute != .none or a.else_dm != null) {
        try w.writeAll(if (a.otherwise) " ELSE " else " || ");
        try alu.write(w, a.compute);
        if (a.else_dm) |dm| {
            if (a.compute != .none) try w.writeAll(" || ");
            try memory(w, .dm, dm);
        }
    }
}

pub fn write(w: *Writer, pc: u24, word: u48) !void {
    const inst = isa.Instruction.decode(word) catch return w.print(".word 0x{x:0>12}", .{word});
    switch (inst) {
        inline else => |a, tag| {
            const T = @TypeOf(a);
            if (@typeInfo(T) == .@"struct") {
                if (tag != .conditional_loop and @hasField(T, "condition") and a.condition != .always) {
                    try w.writeAll("if ");
                    try condition(w, a.condition);
                    try w.writeAll(": ");
                }
                if (tag != .branch_compute and @hasField(T, "compute") and a.compute != .none) {
                    try alu.write(w, a.compute);
                    try w.writeAll(" || ");
                }
            }
        },
    }
    switch (inst) {
        .nop => try w.writeAll("NOP"),
        .idle => try w.writeAll("IDLE"),
        .rframe => try w.writeAll("RFRAME"),
        .cjump => |target| try w.print("CJUMP 0x{x} (DB)", .{target}),
        .bit_reverse => |i| try w.print("BITREV(I{d}, 0)", .{i}),
        .modify => |a| try w.print("MODIFY(I{d}, {d})", .{ a.index, a.offset }),
        .compute_modify => |a| try w.print("MODIFY(I{d}, M{d})", .{ bank(a.space) + a.index, bank(a.space) + a.modifier }),
        .compute => |a| if (a.operation == .none) try w.writeAll("NOP") else try alu.write(w, a.operation),
        .shift_immediate => |a| try alu.shift(w, a.shift),
        .shift_transfer => |a| {
            try alu.shift(w, a.shift);
            try w.writeAll(" || ");
            try memory(w, a.space, a.transfer);
        },
        .dual_transfer => |a| {
            try memory(w, .dm, a.dm);
            try w.writeAll(" || ");
            try memory(w, .pm, a.pm);
        },
        inline .direct, .indexed, .indirect, .displaced => |a| try memory(w, a.space, a),
        .store_immediate => |a| try w.print("{s}(I{d}, M{d}) = 0x{x}", .{ if (a.space == .dm) "DM" else "PM", bank(a.space) + a.index, bank(a.space) + a.modifier, a.value }),
        .move => |a| {
            try reg(w, a.dst);
            try w.writeAll(" = ");
            try reg(w, a.src);
        },
        .immediate => |a| {
            try reg(w, a.reg);
            try w.print(" = 0x{x}", .{a.value});
        },
        inline .bit_test, .system_bit => |a, tag| {
            try w.writeAll(if (tag == .bit_test) "BIT TEST " else if (a.toggle) "BIT TOGGLE " else if (a.clear) "BIT CLEAR " else "BIT SET ");
            try reg(w, @as(u8, 0x70) | a.reg);
            try w.print(" 0x{x}", .{a.mask});
        },
        .stack_op => |bits| {
            const actions = [_][]const u8{ "PUSH LOOP", "POP LOOP", "PUSH STS", "POP STS", "PUSH PCSTK", "POP PCSTK", "FLUSH CACHE" };
            if (bits & 1 != 0 or bits == 0) return w.print(".word 0x{x:0>12}", .{word});
            var first = true;
            for (actions, 0..) |name, i| {
                if (bits & (@as(u8, 128) >> @intCast(i)) == 0) continue;
                if (!first) try w.writeAll(" || ");
                first = false;
                try w.writeAll(name);
            }
        },
        .branch_compute => |a| try branch(w, pc, a),
        .branch => |a| {
            const target = switch (a.target) {
                .absolute => |addr| addr,
                .relative => |off| relative(pc, off),
            };
            try w.print("{s} 0x{x}", .{ if (a.kind == .call) "CALL" else "JUMP", target });
            try flags(w, a);
        },
        .ret => |a| {
            try w.writeAll(if (a.kind == .rti) "RTI" else "RTS");
            try flags(w, a);
        },
        .counted_loop => |a| try w.print("DO 0x{x} count={d}", .{ relative(pc, a.offset), a.count }),
        .register_loop => |a| {
            try w.print("DO 0x{x} count=", .{relative(pc, a.offset)});
            try reg(w, a.reg);
        },
        .conditional_loop => |a| {
            try w.print("DO 0x{x} until=", .{relative(pc, a.offset)});
            try condition(w, a.condition);
        },
    }
}

test "operands, parallel effects, relative targets and unsupported words" {
    const cases = [_]struct { u48, []const u8 }{
        .{ 0x10020000c01f, "R2 = DM[0xc01f]" },
        .{ 0x043ff804022c, "R2 = R2 & R12 || MODIFY(I7, M7)" },
        .{ 0x07000400002e, "if EQ: JUMP 0x8aec (DB)" },
        .{ 0x39732d802000, "R0 = R0 - R0 || DM(I4, M5) = R9 || PM(I12, M13) = R11" },
        .{ 0x013e007fe545, "F14 = F1 * F4 || F5 = F9 + F13 || F15 = F9 - F13" },
        .{ 0x050000000000, ".word 0x050000000000" },
        .{ 0x064004008c11, "if EQ: JUMP 0x8c11 (DB) (LA)" },
        .{ 0x29532d800000, "R9 = DM(I4, M5) || R11 = PM(I12, M13)" },
        .{ 0x29732d800000, "R9 = DM(I4, M5) || PM(I12, M13) = R11" },
        .{ 0xf98049021220, "if EQ: JUMP 0x8ac7 ELSE R2 = R2 || DM(I4, M6) = R2" },
        .{ 0xc00050000000, "if EQ: JUMP (M10, I9) ELSE R0 = DM(I0, M0)" },
        .{ 0x144c00080000, "BIT TOGGLE ASTAT 0x80000" },
        .{ 0x0a3e05000000, "RTS (DB) (LR)" },
        .{ 0x013e00005248, "R2 = R4 + R8 + CI" },
        .{ 0x013e0018c001, "MRF = MRF + R0 * R1 (UUF)" },
        .{ 0x013e000f3113, "F1 = F1 + F3 || F3 = F1 - F3" },
        .{ 0x013e0044a108, "R10 = R0 * R4 (SSFR) || R1 = R10 + R12" },
        .{ 0x013e00204182, "R1 = ashift(R8, R2)" },
        .{ 0x013e00240cc4, "R12 = fext(R12, R4)" },
        .{ 0x013e00280210, "R2 = exp(R1)" },
        .{ 0x013e0028c240, "R2 = lefto(R4)" },
        .{ 0x013e002c0004, "R0 = bset(R0, R4)" },
        .{ 0x013e002c4004, "R0 = bclr(R0, R4)" },
        .{ 0x013e002c8004, "R0 = btgl(R0, R4)" },
        .{ 0x013e002cc014, "btst(R1, R4)" },
        .{ 0x013e002cc114, ".word 0x013e002cc114" },
        .{ 0x072004fffff3, "if NE: JUMP 0x8ab1 (DB)" },
        .{ 0x013e00594140, "F4 = F1 * F4 || F1 = F8 - F12" },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        var w = Writer.fixed(&buffer);
        try write(&w, 0x8abe, case[0]);
        try std.testing.expectEqualStrings(case[1], w.buffered());
    }
}
