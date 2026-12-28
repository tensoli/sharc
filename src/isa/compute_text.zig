const std = @import("std");
const isa = @import("instruction.zig");
const Writer = std.Io.Writer;

pub fn shift(w: *Writer, s: isa.Shift) !void {
    const amount: i8 = @bitCast(@as(u8, @truncate(s.immediate)));
    if (s.op == .btst) return w.print("btst(R{d}, {d})", .{ s.x, amount });
    const assign: []const u8 = switch (s.op) {
        .or_ashift, .or_lshift, .or_fdep, .or_fdep_signed => "|=",
        else => "=",
    };
    const name: []const u8 = switch (s.op) {
        .lshift, .or_lshift => "lshift",
        .ashift, .or_ashift => "ashift",
        .fext, .fext_signed => "fext",
        .fdep, .fdep_signed, .or_fdep, .or_fdep_signed => "fdep",
        else => @tagName(s.op),
    };
    try w.print("R{d} {s} {s}(R{d}, ", .{ s.dst, assign, name, s.x });
    switch (s.op) {
        .fext, .fext_signed, .fdep, .fdep_signed, .or_fdep, .or_fdep_signed => {
            try w.print("{d}, {d})", .{ s.immediate & 63, s.immediate >> 6 });
            if (s.op == .fext_signed or s.op == .fdep_signed or s.op == .or_fdep_signed) try w.writeAll(" (SE)");
        },
        else => try w.print("{d})", .{amount}),
    }
}

fn binary(w: *Writer, r: u8, dst: u4, x: u4, op: u8, y: u4) !void {
    try w.print("{c}{d} = {c}{d} {c} {c}{d}", .{ r, dst, r, x, op, r, y });
}

pub fn write(w: *Writer, c: isa.Compute) !void {
    switch (c) {
        .none => {},
        .compare => |a| {
            const r: u8 = if (a.float) 'F' else 'R';
            try w.print("compare({c}{d}, {c}{d})", .{ r, a.x, r, a.y });
        },
        .binary => |a| {
            const op: u8 = switch (a.op) {
                .add, .fadd => '+',
                .sub, .fsub => '-',
                .bit_and => '&',
                .bit_or => '|',
                .bit_xor => '^',
                .mul_ssi, .mul_uui, .fmul => '*',
                .lshift => return w.print("R{d} = lshift(R{d}, R{d})", .{ a.dst, a.x, a.y }),
            };
            const fp = a.op == .fadd or a.op == .fsub or a.op == .fmul;
            try binary(w, if (fp) 'F' else 'R', a.dst, a.x, op, a.y);
            if (a.op == .mul_ssi) try w.writeAll(" (SSI)");
            if (a.op == .mul_uui) try w.writeAll(" (UUI)");
        },
        .unary => |a| switch (a.op) {
            inline else => |op| try w.print(switch (op) {
                .pass => "R{d} = R{d}",
                .neg => "R{d} = -R{d}",
                .inc => "R{d} = R{d} + 1",
                .dec => "R{d} = R{d} - 1",
                .bit_not => "R{d} = ~R{d}",
                .fpass => "F{d} = F{d}",
                .fabs => "F{d} = abs(F{d})",
                .fix => "R{d} = fix(F{d})",
                .float => "F{d} = float(R{d})",
                .trunc => "R{d} = trunc(F{d})",
            }, .{ a.dst, a.x }),
        },
        .extended => |a| try extended(w, a),
    }
}

fn extended(w: *Writer, a: isa.ExtendedCompute) !void {
    const n = a.dst;
    const x = a.x;
    const y = a.y;
    switch (a.op) {
        .add_sub, .fadd_sub => {
            const r: u8 = if (a.op == .add_sub) 'R' else 'F';
            try binary(w, r, n, x, '+', y);
            try w.writeAll(" || ");
            try binary(w, r, a.secondary, x, '-', y);
        },
        .mul_ssfr_add, .mul_add, .mul_sub, .mul_add_sub => {
            const r: u8 = if (a.op == .mul_ssfr_add) 'R' else 'F';
            try binary(w, r, a.secondary, x >> 2, '*', 4 + (x & 3));
            if (r == 'R') try w.writeAll(" (SSFR)");
            try w.writeAll(" || ");
            try binary(w, r, n, 8 + (y >> 2), if (a.op == .mul_sub) '-' else '+', 12 + (y & 3));
            if (a.op == .mul_add_sub) {
                try w.writeAll(" || ");
                try binary(w, r, a.difference, 8 + (y >> 2), '-', 12 + (y & 3));
            }
        },
        .read_mr, .write_mr => {
            if (a.op == .read_mr) try w.print("R{d} = ", .{n});
            try w.print("MR{d}{c}", .{ a.secondary & 3, @as(u8, if (a.secondary & 4 == 0) 'F' else 'B') });
            if (a.op == .write_mr) try w.print(" = R{d}", .{n});
        },
        .clear_mr => try w.writeAll("MRF = 0"),
        .mul_mr, .mul_uuf, .mul_mr_uuf, .mul_sui, .mul_usf, .mul_ssf, .mul_ssfr, .mac_mr_uuf, .mac_ssi, .mac_mr_ssi, .sub_product => {
            switch (a.op) {
                .mul_mr, .mul_mr_uuf, .mac_mr_uuf, .mac_mr_ssi => try w.writeAll("MRF = "),
                else => try w.print("R{d} = ", .{n}),
            }
            switch (a.op) {
                .mac_mr_uuf, .mac_ssi, .mac_mr_ssi => try w.writeAll("MRF + "),
                .sub_product => try w.writeAll("MRF - "),
                else => {},
            }
            const mode: []const u8 = switch (a.op) {
                .mul_mr, .sub_product => "UUI",
                .mul_sui => "SUI",
                .mul_usf => "USF",
                .mul_ssf => "SSF",
                .mul_ssfr => "SSFR",
                .mac_ssi, .mac_mr_ssi => "SSI",
                else => "UUF",
            };
            try w.print("R{d} * R{d} ({s})", .{ x, y, mode });
        },
        .btst => try w.print("btst(R{d}, R{d})", .{ x, y }),
        inline else => |op| {
            const fmt = comptime switch (op) {
                .add_carry => "R{d} = R{d} + R{d} + CI",
                .sub_borrow => "R{d} = R{d} - R{d} + CI - 1",
                .avg => "R{d} = (R{d} + R{d}) / 2",
                .favg => "F{d} = (F{d} + F{d}) / 2",
                .inc_carry => "R{d} = R{d} + CI",
                .dec_borrow => "R{d} = R{d} + CI - 1",
                .abs, .exp, .leftz, .lefto => "R{d} = " ++ @tagName(op) ++ "(R{d})",
                .min, .max, .clip, .ashift, .fext, .bset, .bclr, .btgl => "R{d} = " ++ @tagName(op) ++ "(R{d}, R{d})",
                .or_shift => "R{d} |= lshift(R{d}, R{d})",
                .fmin, .fmax, .fclip => "F{d} = " ++ @tagName(op)[1..] ++ "(F{d}, F{d})",
                .fneg => "F{d} = -F{d}",
                .copysign => "F{d} = copysign(F{d}, F{d})",
                .rnd, .recips, .rsqrts => "F{d} = " ++ @tagName(op) ++ "(F{d})",
                .mant, .logb => "R{d} = " ++ @tagName(op) ++ "(F{d})",
                .scalb => "F{d} = scalb(F{d}, R{d})",
                .fix_scaled => "R{d} = fix(F{d}, R{d})",
                .float_scaled => "F{d} = float(R{d}, R{d})",
                else => unreachable,
            };
            switch (op) {
                .inc_carry, .dec_borrow, .abs, .exp, .leftz, .lefto, .fneg, .rnd, .recips, .rsqrts, .mant, .logb => try w.print(fmt, .{ n, x }),
                else => try w.print(fmt, .{ n, x, y }),
            }
        },
    }
}
