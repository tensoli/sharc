const std = @import("std");
const Cpu = @import("emulator/cpu.zig").Cpu;
const Instruction = @import("isa/instruction.zig").Instruction;
const native = @import("native");

const inputs = [_]u32{ 0, 1, 42, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff };

fn execute(comptime bytes: []const u8, a: u32, b: u32, c: u32) !u32 {
    return executeWithMemory(bytes, &.{}, a, b, c);
}

fn executeWithMemory(comptime bytes: []const u8, dm: []u32, a: u32, b: u32, c: u32) !u32 {
    return executeAt(bytes, 0, dm, a, b, c);
}

fn executeAt(comptime bytes: []const u8, offset: u24, dm: []u32, a: u32, b: u32, c: u32) !u32 {
    return executeWithin(bytes, offset, dm, a, b, c, 4094);
}

fn executeWithin(comptime bytes: []const u8, offset: u24, dm: []u32, a: u32, b: u32, c: u32, budget: usize) !u32 {
    var program: [2 + @divExact(bytes.len, 6)]u48 = undefined;
    try std.testing.expect(offset < program.len - 2);
    program[0] = 0x06be00000002 + @as(u48, offset);
    program[1] = 0x008000000000;
    for (program[2..], 0..) |*word, i| word.* = std.mem.readInt(u48, bytes[i * 6 ..][0..6], .little);
    var cpu: Cpu = .{ .dm = dm };
    cpu.regs[4] = a;
    cpu.regs[8] = b;
    cpu.regs[12] = c;
    const stack_top: u32 = @intCast(dm.len -| 1);
    cpu.regs[0x17] = stack_top;
    try cpu.run(&program, budget + 2);
    try std.testing.expectEqual(0, cpu.depth);
    try std.testing.expect(cpu.loop == null);
    try std.testing.expectEqual(stack_top, cpu.regs[0x17]);
    try std.testing.expectEqual(2, cpu.pc);
    return cpu.regs[0];
}

test "optimized f32 division refines reciprocals without clobbering live inputs" {
    const bytes = @embedFile("quotient.bin");
    var parallel: usize = 0;
    for (0..bytes.len / 6) |i| {
        const inst = try Instruction.decode(std.mem.readInt(u48, bytes[i * 6 ..][0..6], .little));
        if (inst == .compute and inst.compute.operation == .extended and inst.compute.operation.extended.op == .mul_sub) parallel += 1;
    }
    try std.testing.expectEqual(3, parallel);
    for ([_]f32{ -100, -0.125, 0, 1, 33.25, 1e-10, 1e10 }) |a| {
        for ([_]f32{ -7, 0.25, 1, 3, 10 }) |b| {
            const result: f32 = @bitCast(try execute(bytes, @bitCast(a), @bitCast(b), 0));
            try std.testing.expectApproxEqRel(native.quotient(a, b), result, 0.000001);
            const c: f32 = 3.75;
            const adjusted: f32 = @bitCast(try execute(@embedFile("quotient_live.bin"), @bitCast(a), @bitCast(b), @bitCast(c)));
            try std.testing.expectApproxEqRel(native.adjusted(a, b, c), adjusted, 0.00001);
        }
    }
}

test "word arrays copy and fill with two and one instruction hardware loops" {
    const bytes = @embedFile("bulk.bin");
    var loops: usize = 0;
    for (0..bytes.len / 6) |i| {
        const inst = try Instruction.decode(std.mem.readInt(u48, bytes[i * 6 ..][0..6], .little));
        if (inst != .counted_loop) continue;
        try std.testing.expectEqual(32, inst.counted_loop.count);
        try std.testing.expectEqual(@as(i24, if (loops == 0) 2 else 1), inst.counted_loop.offset);
        loops += 1;
    }
    try std.testing.expectEqual(2, loops);
    for (inputs) |value| {
        var dm: [128]u32 = @splat(0xabababab);
        for (dm[64..96], 0..) |*word, i| word.* = @intCast(i * 12345);
        var expected = dm;
        native.bulk(expected[8..40], expected[64..96], value);
        _ = try executeWithMemory(bytes, &dm, 8 * 4, 64 * 4, value);
        try std.testing.expectEqualSlices(u32, &expected, &dm);
    }
}

test "large and single-element f32 fills preserve value and bounds" {
    const bytes = @embedFile("fill.bin");
    const dm = try std.testing.allocator.alloc(u32, 65542);
    defer std.testing.allocator.free(dm);
    @memset(dm, 0xabababab);
    const bits: u32 = @bitCast(@as(f32, -2.75));
    _ = try executeWithin(bytes, 0, dm, 4, 65538 * 4, bits, 65600);
    for (dm, 0..) |value, i| {
        const filled = (i >= 1 and i <= 65536) or i == 65538;
        try std.testing.expectEqual(if (filled) bits else 0xabababab, value);
    }
}

test "volatile SHARC system bit assembly emits the interrupt sequence" {
    const bytes = @embedFile("system_bits.bin");
    const expected = [_]u48{ 0x142b00001000, 0x142d00000800, 0x142900000800, 0x140d00000800, 0x140b00001000, 0x140a00001000, 0x142e00008000, 0x140c00080000, 0x142c00080000, 0, 0x0a3e00000000 };
    try std.testing.expectEqual(expected.len * 6, bytes.len);
    for (expected, 0..) |word, i| try std.testing.expectEqual(word, std.mem.readInt(u48, bytes[i * 6 ..][0..6], .little));
}

test "counted volatile NOP uses a single-instruction hardware loop" {
    const bytes = @embedFile("delay.bin");
    var found = false;
    for (0..bytes.len / 6) |i| {
        const inst = try Instruction.decode(std.mem.readInt(u48, bytes[i * 6 ..][0..6], .little));
        if (inst != .register_loop) continue;
        try std.testing.expectEqual(1, inst.register_loop.offset);
        try std.testing.expectEqual(0, std.mem.readInt(u48, bytes[(i + 1) * 6 ..][0..6], .little));
        found = true;
    }
    try std.testing.expect(found);
    for ([_][2]u32{ .{ 0, 0 }, .{ 0, 1 }, .{ 0, 500 }, .{ 3, 10 }, .{ 17, 9 }, .{ 0xfffffffe, 0xffffffff } }) |args| {
        try std.testing.expectEqual(@max(args[0], args[1]), try execute(bytes, args[0], args[1], 0));
    }
}

fn receiveOffset() !u24 {
    const map = @embedFile("transfer.bin.map.yaml");
    const line = std.mem.cutPrefix(u8, map, "\"configure\": 0\n\"received\": ") orelse return error.UnexpectedExport;
    return std.fmt.parseUnsigned(u24, std.mem.trimEnd(u8, line, "\n"), 10);
}

test "interrupting every nested call boundary preserves caller saves" {
    const calls = @embedFile("calls.bin");
    const transfer = @embedFile("transfer.bin");
    const entry = 0x40;
    const handler = entry + @divExact(calls.len, 6);
    var program: [handler + @divExact(transfer.len, 6)]u48 = @splat(0);
    program[0] = 0x06be00000000 | entry;
    program[1] = 0x008000000000;
    program[0x2c] = 0x063e00000000 | @as(u48, @intCast(handler + try receiveOffset()));
    for (program[entry..handler], 0..) |*word, i| word.* = std.mem.readInt(u48, calls[i * 6 ..][0..6], .little);
    for (program[handler..], 0..) |*word, i| word.* = std.mem.readInt(u48, transfer[i * 6 ..][0..6], .little);
    var dm: [0xc100]u32 = @splat(0);
    var main: Cpu = .{ .dm = &dm, .mode1 = 0x1000, .imask = 0x800 };
    main.regs[4] = 0x12345678;
    main.regs[8] = 99;
    main.regs[12] = 0xfeedface;
    main.regs[0x17] = 127;
    const expected = native.nested(main.regs[4], main.regs[8], main.regs[12]);
    var steps: usize = 0;
    while (!main.idle) : (steps += 1) {
        try std.testing.expect(steps < 512);
        const saved = dm[0..128].*;
        var interrupted = main;
        interrupted.irptl = 0x800;
        try std.testing.expect(try interrupted.serviceInterrupt(0));
        try interrupted.run(&program, 512);
        try std.testing.expectEqual(expected, interrupted.regs[0]);
        try std.testing.expectEqual(127, interrupted.regs[0x17]);
        try std.testing.expectEqual(0, interrupted.depth);
        try std.testing.expectEqual(steps + 1, dm[0xc024]);
        dm[0..128].* = saved;
        main.run(&program, 1) catch |err| switch (err) {
            error.StepLimit => {},
            else => return err,
        };
    }
}

test "Zig configures paired SPORT1 transfers and handles receive interrupts" {
    const bytes = @embedFile("transfer.bin");
    const offset = try receiveOffset();
    const base = 0x8100;
    const program = try std.testing.allocator.alloc(u48, base + @divExact(bytes.len, 6));
    defer std.testing.allocator.free(program);
    @memset(program, 0);
    for (program[base..], 0..) |*word, i| word.* = std.mem.readInt(u48, bytes[i * 6 ..][0..6], .little);
    program[0x802c] = 0x063e00000000 | @as(u48, base + offset);
    program[1] = 0x008000000000;
    program[2] = 0x008000000000;
    var dm: [0xd000]u32 = @splat(0);
    _ = try executeAt(bytes, 0, &dm, 0x1234, 0, 0);
    try std.testing.expectEqualSlices(u32, &.{ 0x2c046, 1, 1, 0xc0c0 }, dm[0xc043..0xc047]);
    try std.testing.expectEqualSlices(u32, &.{ 0x2c04e, 1, 1, 0xc4e5 }, dm[0xc04b..0xc04f]);
    try std.testing.expectEqual(0x27000b, dm[0xf4]);
    try std.testing.expectEqual(0x27000b, dm[0xf6]);
    try std.testing.expectEqual(0xf24f1, dm[0xf0]);
    try std.testing.expectEqual(0xc24f1, dm[0xf1]);
    var cpu: Cpu = .{ .dm = &dm, .pc = 1, .mode1 = 0x1000, .imask = 0x800 };
    for (&cpu.regs, 0..) |*reg, i| reg.* = @intCast(0x1500 + i);
    cpu.regs[0x17] = dm.len - 1;
    const before = cpu.regs;
    for (1..3) |n| {
        const input: u32 = @intCast(n * 100);
        cpu.negative = n == 1;
        cpu.zero = n == 2;
        try std.testing.expectEqual(0x1234, try cpu.sport1Transfer(input));
        try std.testing.expectEqual(input, dm[0xc4e5]);
        try std.testing.expectEqual(0x800, cpu.irptl);
        try std.testing.expect(try cpu.serviceInterrupt(0x8000));
        try cpu.run(program, 512);
        try std.testing.expectEqual(n, dm[0xc024]);
        try std.testing.expectEqual(n + 1, cpu.pc);
        try std.testing.expectEqualSlices(u32, &before, &cpu.regs);
        try std.testing.expectEqual(n == 1, cpu.negative);
        try std.testing.expectEqual(n == 2, cpu.zero);
        try std.testing.expectEqual(0, cpu.depth);
        try std.testing.expectEqual(0, cpu.irptl);
        try std.testing.expect(cpu.interrupt == null);
    }
}

test "export maps use PM word offsets and honor named entry selection" {
    const sorted = @embedFile("api.bin");
    const named = @embedFile("named.bin");
    try std.testing.expectEqualStrings("\"add\": 0\n\"reset\": 2\n", @embedFile("api.bin.map.yaml"));
    try std.testing.expectEqualStrings("\"reset\": 0\n\"add\": 1\n", @embedFile("named.bin.map.yaml"));
    try std.testing.expectEqual(18, sorted.len);
    try std.testing.expectEqual(18, named.len);
    try std.testing.expectEqual(42, try executeAt(sorted, 0, &.{}, 35, 7, 0));
    try std.testing.expectEqual(42, try executeAt(named, 1, &.{}, 35, 7, 0));
    _ = try executeAt(sorted, 2, &.{}, 0, 0, 0);
    _ = try executeAt(named, 0, &.{}, 0, 0, 0);
}

test "exports share a single helper and data image" {
    const bytes = @embedFile("shared.bin");
    const image = @embedFile("shared.bin.dm");
    try std.testing.expectEqualSlices(u8, &.{ 7, 0, 0, 0 }, image);
    var lines = std.mem.splitScalar(u8, @embedFile("shared.bin.map.yaml"), '\n');
    var offsets: [3]u24 = undefined;
    for ([_][]const u8{ "\"add\": ", "\"read\": ", "\"subtract\": " }, &offsets) |prefix, *offset| {
        const line = lines.next() orelse return error.MissingExport;
        const number = std.mem.cutPrefix(u8, line, prefix) orelse return error.UnexpectedExport;
        offset.* = try std.fmt.parseUnsigned(u24, number, 10);
    }
    try std.testing.expectEqualStrings("", lines.rest());
    try std.testing.expect(offsets[0] == 0 and offsets[0] < offsets[1] and offsets[1] < offsets[2]);
    var target: ?i32 = null;
    var calls: usize = 0;
    for (0..bytes.len / 6) |pc| {
        const inst = try Instruction.decode(std.mem.readInt(u48, bytes[pc * 6 ..][0..6], .little));
        if (inst != .branch or inst.branch.kind != .call) continue;
        const dst = @as(i32, @intCast(pc)) + inst.branch.target.relative;
        if (target) |previous| try std.testing.expectEqual(previous, dst);
        try std.testing.expect(dst > offsets[2]);
        target = dst;
        calls += 1;
    }
    try std.testing.expectEqual(2, calls);
    var dm: [1050]u32 = @splat(0);
    loadImage(image, &dm);
    try std.testing.expectEqual(7, try executeAt(bytes, offsets[1], &dm, 0, 0, 0));
    try std.testing.expectEqual(42, try executeAt(bytes, offsets[0], &dm, 35, 0, 0));
    try std.testing.expectEqual(33, try executeAt(bytes, offsets[2], &dm, 9, 0, 0));
    try std.testing.expectEqual(33, try executeAt(bytes, offsets[1], &dm, 0, 0, 0));
}

test "immediate shifts and bit operations preserve the full word" {
    const bytes = @embedFile("bit_fields.bin");
    try std.testing.expect(bytes.len <= 9 * 6);
    var shifts: usize = 0;
    for (0..bytes.len / 6) |i| {
        const inst = try Instruction.decode(std.mem.readInt(u48, bytes[i * 6 ..][0..6], .little));
        if (inst == .shift_immediate) {
            shifts += 1;
            if (inst.shift_immediate.shift.op != .fext) try std.testing.expect(inst.shift_immediate.shift.immediate < 256);
        }
    }
    try std.testing.expectEqual(6, shifts);
    var prng = std.Random.DefaultPrng.init(21065);
    for (0..512) |_| {
        const x = prng.random().int(u32);
        const y = prng.random().int(u32);
        try std.testing.expectEqual(native.fields(x, @bitCast(y)), try execute(bytes, x, y, 0));
    }
    for ([_]u32{ 0, 0x80000000, 1, 0x80000001, 0x7f800000, 0xff800000, 0x7fc12345, 0xff812345 }) |x|
        try std.testing.expectEqual(x ^ 0x80000000, try execute(@embedFile("negate.bin"), x, 0, 0));
}

test "unsigned ordering uses carry and keeps both operands live" {
    const bytes = @embedFile("unsigned_order.bin");
    var branches: usize = 0;
    for (0..bytes.len / 6) |i| {
        const inst = try Instruction.decode(std.mem.readInt(u48, bytes[i * 6 ..][0..6], .little));
        if (inst == .branch and (inst.branch.condition == .ac or inst.branch.condition == .not_ac)) branches += 1;
    }
    try std.testing.expectEqual(4, branches);
    for (inputs) |x| {
        for (inputs) |y| try std.testing.expectEqual(native.unsignedOrder(x, y), try execute(bytes, x, y, 0));
    }
}

test "wrapping products, shifts, magnitude and integer casts" {
    try std.testing.expectEqual(12, @embedFile("magnitude.bin").len);
    try std.testing.expect(@embedFile("signed_math.bin").len <= 6 * 6);
    try std.testing.expect(@embedFile("extend.bin").len <= 6 * 6);
    var prng = std.Random.DefaultPrng.init(0x21065d);
    const random = prng.random();
    for (0..1024) |i| {
        const a = if (i < inputs.len * 32) inputs[i / 32] else random.int(u32);
        const b = if (i < inputs.len * 32) 1 else random.int(u32);
        const n: u32 = @intCast(i);
        const x: i32 = @bitCast(a);
        const y: i32 = @bitCast(b);
        errdefer std.debug.print("a={x} b={x} amount={d}\n", .{ a, b, n });
        try std.testing.expectEqual(native.shifts(a, b, n), try execute(@embedFile("shifts.bin"), a, b, n));
        try std.testing.expectEqual(native.signedMath(x, y, n), @as(i32, @bitCast(try execute(@embedFile("signed_math.bin"), a, b, n))));
        try std.testing.expectEqual(native.extend(x, b), @as(i32, @bitCast(try execute(@embedFile("extend.bin"), a, b, 0))));
        try std.testing.expectEqual(native.magnitude(x), try execute(@embedFile("magnitude.bin"), a, 0, 0));
    }
}

test "unsigned float conversions across rounding and sign boundaries" {
    var prng = std.Random.DefaultPrng.init(0x21065e);
    const random = prng.random();
    const edges = [_]u32{ 0, 1, 16777215, 16777216, 16777217, 2147483520, 2147483647, 2147483648, 2147483777, 4294967040, 4294967295 };
    for (0..1024) |i| {
        const x = if (i < edges.len) edges[i] else random.int(u32);
        const f = native.unsignedFloat(x);
        try std.testing.expectEqual(@as(u32, @bitCast(f)), try execute(@embedFile("unsigned_float.bin"), x, 0, 0));
        if (f < 4294967296.0)
            try std.testing.expectEqual(native.unsignedTrunc(f), try execute(@embedFile("unsigned_trunc.bin"), @bitCast(f), 0, 0));
    }
    for ([_]f32{ -0.0, 0.125, 1.99, 12345.75 }) |f| {
        try std.testing.expectEqual(native.unsignedTrunc(f), try execute(@embedFile("unsigned_trunc.bin"), @bitCast(f), 0, 0));
    }
}

fn checkDivision(a: u32, b: u32) !void {
    if (b == 0) return;
    errdefer std.debug.print("a={x} b={x}\n", .{ a, b });
    var dm = [_]u32{ 0xabcdef01, 0, 0x12345678 };
    var rem: u32 = undefined;
    const quotient = native.ratio(a, b, &rem);
    try std.testing.expectEqual(quotient, try executeWithMemory(@embedFile("ratio.bin"), &dm, a, b, 4));
    try std.testing.expectEqualSlices(u32, &.{ 0xabcdef01, rem, 0x12345678 }, &dm);
    if (a == 0x80000000 and b == 0xffffffff) return;
    var signed_rem: i32 = undefined;
    const signed_q = native.divide(@bitCast(a), @bitCast(b), &signed_rem);
    const actual = try executeWithMemory(@embedFile("divide.bin"), &dm, a, b, 4);
    try std.testing.expectEqual(signed_q, @as(i32, @bitCast(actual)));
    try std.testing.expectEqualSlices(u32, &.{ 0xabcdef01, @bitCast(signed_rem), 0x12345678 }, &dm);
}

test "constant unsigned dividends skip leading zero bits" {
    const bytes = @embedFile("constant_dividend.bin");
    var loops: usize = 0;
    for (0..bytes.len / 6) |i| {
        const inst = try Instruction.decode(std.mem.readInt(u48, bytes[i * 6 ..][0..6], .little));
        if (inst == .counted_loop) {
            try std.testing.expectEqual(7, inst.counted_loop.count);
            loops += 1;
        }
    }
    try std.testing.expectEqual(2, loops);
    for ([_]u32{ 1, 2, 3, 8, 63, 64, 65, 66, 0x80000000, 0xffffffff }) |d| {
        var dm: [2]u32 = @splat(0);
        try std.testing.expectEqual(64 / d, try executeWithMemory(bytes, &dm, d, 4, 0));
        try std.testing.expectEqual(65 % d, dm[1]);
    }
}

test "signed and unsigned integer division and remainder" {
    inline for (.{ "divide.bin", "ratio.bin" }) |file| {
        const bytes = @embedFile(file);
        var loops: usize = 0;
        for (0..bytes.len / 6) |i| {
            const inst = try Instruction.decode(std.mem.readInt(u48, bytes[i * 6 ..][0..6], .little));
            if (inst != .counted_loop) continue;
            loops += 1;
            try std.testing.expectEqual(32, inst.counted_loop.count);
            try std.testing.expectEqual(4, inst.counted_loop.offset);
        }
        try std.testing.expectEqual(2, loops);
    }
    for (inputs) |a| {
        for (inputs) |b| try checkDivision(a, b);
    }
    for (0..32) |i| {
        const divisor = @as(u32, 1) << @intCast(i);
        for ([_]u32{ divisor - 1, divisor, divisor + 1, 0xffffffff }) |a| {
            try checkDivision(a, divisor);
            try checkDivision(a, 0 -% divisor);
        }
    }
    var prng = std.Random.DefaultPrng.init(0x21065f);
    const random = prng.random();
    for (0..512) |i| {
        const a = random.int(u32);
        const b = random.int(u32) >> @as(u5, @truncate(i));
        try checkDivision(a, if (i % 2 == 0) b else 0 -% b);
    }
}

test "spills survive calls, branch results and early returns" {
    const bytes = @embedFile("pressure.bin");
    const first = try Instruction.decode(std.mem.readInt(u48, bytes[0..6], .little));
    try std.testing.expect(first == .modify and first.modify.index == 7 and first.modify.offset < 0);
    var prng = std.Random.DefaultPrng.init(0x21065c);
    const random = prng.random();
    for (0..64) |case| {
        var dm: [128]u32 = @splat(0xabcdef01);
        for (dm[1..19]) |*value| value.* = random.int(u32);
        const key: u32 = if (case < 8) @intCast(case) else random.int(u32);
        const before = dm;
        const expected = native.pressure(dm[1..].ptr, key);
        try std.testing.expectEqual(expected, try executeWithMemory(bytes, &dm, 4, key, 0));
        try std.testing.expectEqualSlices(u32, before[0..32], dm[0..32]);
    }
    var short: [2]u32 = @splat(0);
    try std.testing.expectError(error.DataBounds, executeWithMemory(bytes, &short, 4, 1, 0));
}

test "inline pointer arguments preserve local updates and addressable bindings" {
    for (inputs) |initial| {
        var dm: [32]u32 = @splat(0xfeedface);
        const total = try executeWithMemory(@embedFile("bindings.bin"), &dm, initial, 7, 0);
        try std.testing.expectEqual(initial *% 2 +% 21, total);
        const twice = try executeWithMemory(@embedFile("escaping.bin"), &dm, initial, 0, 0);
        try std.testing.expectEqual(initial *% 2, twice);
    }
}

test "recursive frames keep local addresses distinct" {
    for (0..16) |n| {
        var dm: [128]u32 = @splat(0xfeedface);
        const expected = native.framed(@intCast(n));
        try std.testing.expectEqual(expected, try executeWithMemory(@embedFile("frame.bin"), &dm, @intCast(n), 0, 0));
        try std.testing.expectEqual(0xfeedface, dm[0]);
    }
}

test "stack arrays survive calls inside a loop" {
    for (inputs) |initial| {
        for (0..10) |n| {
            var dm: [32]u32 = @splat(0xfeedface);
            const expected = native.scratch(initial, 0x80000001, @intCast(n));
            const actual = try executeWithMemory(@embedFile("scratch.bin"), &dm, initial, 0x80000001, @intCast(n));
            try std.testing.expectEqual(expected, actual);
            try std.testing.expectEqual(0xfeedface, dm[0]);
        }
    }
}

fn loadImage(comptime image: []const u8, dm: []u32) void {
    for (dm[1024..][0..@divExact(image.len, 4)], 0..) |*word, i| {
        word.* = std.mem.readInt(u32, image[i * 4 ..][0..4], .little);
    }
}

test "initialized global survives successive entry calls" {
    const image = @embedFile("globals.bin.dm");
    try std.testing.expectEqualSlices(u8, &.{ 7, 0, 0, 0 }, image);
    var dm: [1026]u32 = @splat(0xdeadbeef);
    loadImage(image, &dm);
    for (8..12) |expected| {
        try std.testing.expectEqual(expected, try executeWithMemory(@embedFile("globals.bin"), &dm, 0, 0, 0));
        try std.testing.expectEqual(expected, dm[1024]);
    }
    try std.testing.expectEqual(0xdeadbeef, dm[1023]);
    try std.testing.expectEqual(0xdeadbeef, dm[1025]);
}

test "global structure and constant table share one word image" {
    const image = @embedFile("table.bin.dm");
    var dm: [1031]u32 = @splat(0xdeadbeef);
    const weights = [_]u32{ 3, 5, 11, 17 };
    try std.testing.expectEqual(24, image.len);
    loadImage(image, &dm);
    try std.testing.expectEqualSlices(u32, &.{ 0, 12, 3, 5, 11, 17 }, dm[1024..1030]);
    var sum: u32 = 12;
    for (0..32) |i| {
        sum += weights[i & 3];
        const count: u32 = @intCast(i + 1);
        const result = try executeWithMemory(@embedFile("table.bin"), &dm, @intCast(i), 0, 0);
        try std.testing.expectEqual(count ^ sum, result);
        try std.testing.expectEqualSlices(u32, &.{ count, sum }, dm[1024..1026]);
        try std.testing.expectEqualSlices(u32, &weights, dm[1026..1030]);
    }
    try std.testing.expectEqual(0xdeadbeef, dm[1023]);
    try std.testing.expectEqual(0xdeadbeef, dm[1030]);
}

test "indexed records preserve neighboring fields and array elements" {
    const Sample = native.records.Sample;
    var prng = std.Random.DefaultPrng.init(0x21065b);
    const random = prng.random();
    var samples: [8]Sample = undefined;
    for (&samples) |*sample| {
        sample.* = .{
            .id = random.int(u32),
            .bins = .{ random.int(u32), random.int(u32), random.int(u32) },
            .gain = random.float(f32),
            .offset = random.int(i32),
            .total = random.int(u32),
        };
    }
    var dm: [2 + @sizeOf(@TypeOf(samples)) / 4]u32 = @splat(0xdeadbeef);
    const bytes = std.mem.sliceAsBytes(dm[1 .. dm.len - 1]);
    @memcpy(bytes, std.mem.asBytes(&samples));
    for (0..samples.len) |i| {
        const bias = random.int(u32);
        const expected = native.records.updateSample(&samples, i, bias);
        const result = try executeWithMemory(@embedFile("records.bin"), &dm, 4, @intCast(i), bias);
        try std.testing.expectEqual(expected, result);
        try std.testing.expectEqualSlices(u8, std.mem.asBytes(&samples), bytes);
        try std.testing.expectEqual(0xdeadbeef, dm[0]);
        try std.testing.expectEqual(0xdeadbeef, dm[dm.len - 1]);
    }
}

test "native and SHARC arithmetic, calls and control flow agree" {
    var prng = std.Random.DefaultPrng.init(0x21065);
    const random = prng.random();
    for (0..512) |case| {
        const a = random.int(u32);
        const b = random.int(u32);
        const c = random.int(u32);
        errdefer std.debug.print("case {d}: {x} {x} {x}\n", .{ case, a, b, c });
        try std.testing.expectEqual(native.expression(a, b, c), try execute(@embedFile("expression.bin"), a, b, c));
        const diff = native.difference(@bitCast(a), @bitCast(b));
        try std.testing.expectEqual(@as(u32, @bitCast(diff)), try execute(@embedFile("branch.bin"), a, b, 0));
        try std.testing.expectEqual(native.maximum(a, b), try execute(@embedFile("unsigned.bin"), a, b, 0));
        try std.testing.expectEqual(native.sum(a % 64, b % 64), try execute(@embedFile("loop.bin"), a % 64, b % 64, 0));
        try std.testing.expectEqual(native.countPairs(a % 9, b % 9), try execute(@embedFile("nested.bin"), a % 9, b % 9, 0));
        var stack: [16]u32 = undefined;
        try std.testing.expectEqual(native.nested(a, b, c), try executeWithMemory(@embedFile("calls.bin"), &stack, a, b, c));
    }
}

test "native and SHARC array updates and dot products agree" {
    var prng = std.Random.DefaultPrng.init(0x21065a);
    const random = prng.random();
    for (0..512) |case| {
        const start = random.intRangeAtMost(u32, 1, 8);
        const count = random.intRangeAtMost(u32, 0, 24);
        const bias = random.int(u32);
        errdefer std.debug.print("case {d}: start={d} count={d} bias={x}\n", .{ case, start, count, bias });
        var dm: [49]u32 = undefined;
        for (&dm) |*w| w.* = random.int(u32);
        var expected = dm;
        const total = native.accumulate(expected[start..].ptr, count, bias);
        try std.testing.expectEqual(total, try executeWithMemory(@embedFile("memory.bin"), &dm, start * 4, count, bias));
        try std.testing.expectEqualSlices(u32, &expected, &dm);

        var x: [24]f32 = undefined;
        var y: [24]f32 = undefined;
        for (&x, &y, 0..) |*a, *b, i| {
            a.* = random.float(f32) * 2 - 1;
            b.* = random.float(f32) * 2 - 1;
            dm[1 + i] = @bitCast(a.*);
            dm[25 + i] = @bitCast(b.*);
        }
        expected = dm;
        const dot = native.dot(&x, &y, count);
        try std.testing.expectEqual(@as(u32, @bitCast(dot)), try executeWithMemory(@embedFile("dot.bin"), &dm, 4, 100, count));
        try std.testing.expectEqualSlices(u32, &expected, &dm);
    }
}

fn checkBudget(comptime bytes: []const u8, words: usize, registers: usize) !void {
    try std.testing.expect(bytes.len / 6 <= words);
    var used: std.StaticBitSet(16) = .empty;
    for (0..bytes.len / 6) |i| {
        const inst = try Instruction.decode(std.mem.readInt(u48, bytes[i * 6 ..][0..6], .little));
        switch (inst) {
            inline .immediate, .indexed, .direct, .indirect => |m| if (m.reg < 16) used.set(m.reg),
            .move => |m| {
                if (m.src < 16) used.set(m.src);
                if (m.dst < 16) used.set(m.dst);
            },
            .register_loop => |l| used.set(l.reg),
            .shift_immediate => |s| {
                used.set(s.shift.dst);
                used.set(s.shift.x);
            },
            else => {},
        }
        const op = switch (inst) {
            .compute => |c| c.operation,
            .move => |m| m.compute,
            .indirect => |m| m.compute,
            else => continue,
        };
        switch (op) {
            .none => {},
            .extended => return error.UnexpectedCompilerCompute,
            .compare => |c| {
                used.set(c.x);
                used.set(c.y);
            },
            .unary => |u| {
                used.set(u.x);
                used.set(u.dst);
            },
            .binary => |b| {
                used.set(b.x);
                used.set(b.y);
                used.set(b.dst);
            },
        }
    }
    try std.testing.expect(used.count() <= registers);
}

fn loopLength(comptime bytes: []const u8) !?i24 {
    for (0..bytes.len / 6) |i| {
        const inst = try Instruction.decode(std.mem.readInt(u48, bytes[i * 6 ..][0..6], .little));
        if (inst == .register_loop) return inst.register_loop.offset;
    }
    return null;
}

test "hardware loop eligibility and scheduled body sizes" {
    try checkBudget(@embedFile("dot.bin"), 27, 9);
    try checkBudget(@embedFile("memory.bin"), 20, 8);
    try checkBudget(@embedFile("stride.bin"), 22, 7);
    try std.testing.expectEqual(@as(?i24, 3), try loopLength(@embedFile("dot.bin")));
    try std.testing.expectEqual(@as(?i24, 3), try loopLength(@embedFile("memory.bin")));
    try std.testing.expect(try loopLength(@embedFile("range.bin")) != null);
    try std.testing.expectEqual(@as(?i24, 3), try loopLength(@embedFile("stride.bin")));
    try std.testing.expectEqual(@as(?i24, 3), try loopLength(@embedFile("decimate.bin")));
    try std.testing.expect(try loopLength(@embedFile("stride3.bin")) == null);
    try std.testing.expect(try loopLength(@embedFile("loop.bin")) == null);
    try std.testing.expect(try loopLength(@embedFile("nested.bin")) == null);
}

test "hardware loop preserves nonzero initial and final counters" {
    var words = [_]u32{ 77, 12, 0xffffffff, 7, 0x80000000, 0, 9 };
    for (0..words.len) |start| {
        for (0..words.len) |end| {
            var sum: u32 = 0;
            var i = start;
            while (i < end) : (i += 1) sum +%= words[i + 1];
            const result = try executeWithMemory(@embedFile("range.bin"), &words, 4, @intCast(start), @intCast(end));
            try std.testing.expectEqual(sum ^ @as(u32, @intCast(i)), result);
        }
    }
    try std.testing.expectEqual(0xffffffff, try execute(@embedFile("range.bin"), 4, 0xffffffff, 3));
    try std.testing.expectEqual(0, try execute(@embedFile("range.bin"), 4, 0, 0));
    for (0..words.len) |end| {
        var sum: u32 = 0;
        var i: usize = 0;
        while (i < end) : (i += 2) sum +%= words[i + 1];
        try std.testing.expectEqual(sum, try executeWithMemory(@embedFile("stride.bin"), &words, 4, @intCast(end), 0));
    }
}

test "decimation preserves partial strides and the final counter" {
    var random = std.Random.DefaultPrng.init(0x21065b);
    var dm: [66]u32 = undefined;
    for (&dm) |*value| value.* = random.random().int(u32);
    for (0..dm.len) |end| {
        const limit: u32 = @intCast(end);
        const available = dm[0 .. end + 1];
        try std.testing.expectEqual(native.stride3(dm[1..].ptr, limit), try executeWithMemory(@embedFile("stride3.bin"), available, 4, limit, 0));
        for (0..10) |start| {
            const first: u32 = @intCast(start);
            const expected = native.decimate(dm[1..].ptr, first, limit);
            try std.testing.expectEqual(expected, try executeWithMemory(@embedFile("decimate.bin"), available, 4, first, limit));
        }
    }
}

test "dot pipeline reads exactly the requested pairs and preserves rounding order" {
    const bytes = @embedFile("dot.bin");
    try std.testing.expectEqual(0, try execute(bytes, 4, 4, 0));
    var dm: [258]u32 = undefined;
    var data: [257]f32 = undefined;
    const pattern = [_]f32{ 16777216, 1, -16777216, 1.0000001, -0.5, 0.125, -0.0 };
    for (&data, 0..) |*value, i| {
        value.* = pattern[i % pattern.len];
        dm[1 + i] = @bitCast(value.*);
    }
    for ([_]usize{ 1, 2, 3, 4, 7, 16, 63, 128, 256 }) |n| {
        const expected = native.dot(&data, data[1..].ptr, n);
        const result = try executeWithin(bytes, 0, dm[0 .. n + 2], 4, 8, @intCast(n), 22 + 3 * n);
        try std.testing.expectEqual(@as(u32, @bitCast(expected)), result);
    }
}

test "dot product accumulates f32 values from distinct DM ranges" {
    const x = [_]f32{ 1.5, -2.0, 0.1, 0.0, 123.25, -0.75, 0.3 };
    const y = [_]f32{ 3, 0.5, -0.3, 12345, 0.25, -1.5, 0.1 };
    var dm: [16]u32 = @splat(0xdeadbeef);
    for (x, y, 0..) |a, b, i| {
        dm[1 + i] = @bitCast(a);
        dm[9 + i] = @bitCast(b);
    }
    const original = dm;
    var expected: f32 = 0;
    for (0..x.len + 1) |count| {
        if (count != 0) expected += x[count - 1] * y[count - 1];
        const actual = try executeWithMemory(@embedFile("dot.bin"), &dm, 4, 36, @intCast(count));
        try std.testing.expectEqual(@as(u32, @bitCast(expected)), actual);
        try std.testing.expectEqualSlices(u32, &original, &dm);
    }
}

test "f32 calls, signed conversion, absolute value and negation" {
    for ([_]f32{ 0.0, -0.0, -4.25, 0.1, 16777216, std.math.inf(f32) }) |value| {
        for ([_]i32{ 0, 1, -3, 16777217, -2147483648, 2147483647 }) |offset| {
            var dm: [32]u32 = @splat(0);
            const result = try executeWithMemory(@embedFile("scale.bin"), &dm, 4, @bitCast(value), @bitCast(offset));
            const expected = @abs(value - @as(f32, @floatFromInt(offset))) * 0.25;
            try std.testing.expectEqual(@as(u32, @bitCast(expected)), dm[1]);
            try std.testing.expectEqual(@as(u32, @bitCast(-expected)), result);
        }
    }
}

test "floating point comparisons include unordered values and signed zero" {
    const values = [_]f32{ -std.math.inf(f32), -1.5, -0.0, 0.0, 0.5, std.math.inf(f32), std.math.nan(f32) };
    for (values) |a| {
        for (values) |b| {
            const expected: i32 = if (a > b) 1 else if (a < b) -1 else if (a == b) 0 else 2;
            const result = try execute(@embedFile("order.bin"), @bitCast(a), @bitCast(b), 0);
            try std.testing.expectEqual(expected, @as(i32, @bitCast(result)));
        }
    }
}

test "in-range f32 conversion truncates toward zero" {
    for ([_]f32{ -2147483648, -99.75, -0.9, 0, 0.75, 24.9, 2147483520 }) |value| {
        const result = try execute(@embedFile("truncate.bin"), @bitCast(value), 0, 0);
        try std.testing.expectEqual(@as(i32, @intFromFloat(value)), @as(i32, @bitCast(result)));
    }
}

test "dead call arguments can rotate and repeat without a data stack" {
    const bytes = @embedFile("permute.bin");
    for (inputs) |a| {
        for (inputs) |b| {
            for (inputs) |c| {
                try std.testing.expectEqual(native.permute(a, b, c), try execute(bytes, a, b, c));
            }
        }
    }
}

test "nested calls permute arguments and preserve live values" {
    const bytes = @embedFile("calls.bin");
    for (inputs) |a| {
        for (inputs) |b| {
            for (inputs) |c| {
                var dm: [16]u32 = @splat(0x55aa55aa);
                const delta = a -% c;
                const combined = (delta -% b) ^ c;
                const expected = ((a +% b) ^ combined) +% delta;
                try std.testing.expectEqual(expected, try executeWithMemory(bytes, &dm, a, b, c));
                try std.testing.expectEqual(0x55aa55aa, dm[8]);
            }
        }
    }
}

test "recursive calls balance the data and return stacks" {
    const bytes = @embedFile("recursive.bin");
    var dm: [64]u32 = @splat(0x12345678);
    for (0..29) |n| {
        const expected: u32 = @intCast(n * (n + 1) / 2);
        try std.testing.expectEqual(expected, try executeWithMemory(bytes, &dm, @intCast(n), 0, 0));
    }
    try std.testing.expectEqual(0x12345678, dm[35]);
    try std.testing.expectError(error.StackOverflow, executeWithMemory(bytes, &dm, 29, 0, 0));
    try std.testing.expectEqual(3, try executeWithMemory(bytes, dm[0..2], 2, 0, 0));
    try std.testing.expectError(error.DataBounds, executeWithMemory(bytes, dm[0..1], 2, 0, 0));
}

test "void call preserves a pointer and a value across a store" {
    for (inputs) |value| {
        var dm: [8]u32 = @splat(99);
        const result = try executeWithMemory(@embedFile("call_store.bin"), &dm, 4, value, 0);
        try std.testing.expectEqual(99 ^ value, result);
        try std.testing.expectEqualSlices(u32, &.{ 99, value, 99, 99, 99 }, dm[0..5]);
    }
}

test "array indexing changes only the requested words" {
    for (1..5) |start| {
        for (0..7) |count| {
            for (inputs) |bias| {
                var words = [_]u32{ 94, 0, 0x7fffffff, 42, 0xffffffff, 7, 0x80000000, 13, 61, 30, 104 };
                var expected = words;
                var total: u32 = 0;
                for (expected[start..][0..count]) |*word| {
                    word.* +%= bias;
                    total +%= word.*;
                }
                const actual = try executeWithMemory(@embedFile("memory.bin"), &words, @intCast(start * 4), @intCast(count), bias);
                try std.testing.expectEqual(total, actual);
                try std.testing.expectEqualSlices(u32, &expected, &words);
            }
        }
    }
}

test "signed pointer arithmetic and aliased destination" {
    for (1..5) |index| {
        for (1..8) |dst| {
            var words = [_]u32{ 31, 0xffffffff, 0x7fffffff, 87, 0x80000000, 5, 6, 70 };
            const before = words[dst];
            var expected = words;
            expected[dst] = words[index] -% words[index + 2];
            const old = try executeWithMemory(@embedFile("pointer.bin"), &words, @intCast(dst * 4), 4, @intCast(index));
            try std.testing.expectEqual(before, old);
            try std.testing.expectEqualSlices(u32, &expected, &words);
        }
    }
}

test "returned pointers stay byte addressed" {
    try std.testing.expect(@embedFile("advance.bin").len <= 3 * 6);
    for (0..16) |index| {
        const ptr = try execute(@embedFile("advance.bin"), 12, @intCast(index), 0);
        try std.testing.expectEqual(12 + index * 4, ptr);
    }
}

test "volatile read, write and read remain ordered" {
    const bytes = @embedFile("volatile.bin");
    var accesses: usize = 0;
    for (0..bytes.len / 6) |i| {
        const word = std.mem.readInt(u48, bytes[i * 6 ..][0..6], .little);
        const inst = try Instruction.decode(word);
        if (inst == .indexed) {
            try std.testing.expectEqual(accesses == 1, inst.indexed.direction == .store);
            accesses += 1;
        }
    }
    try std.testing.expectEqual(3, accesses);
    var words = [_]u32{ 1, 2, 3 };
    try std.testing.expectEqual(99, try executeWithMemory(bytes, &words, 4, 99, 0));
    try std.testing.expectEqualSlices(u32, &.{ 1, 99, 3 }, &words);
    try std.testing.expectError(error.DataBounds, executeWithMemory(bytes, &words, 12, 0, 0));
}

test "fixed byte address maps to the fourth DM word" {
    var words = [_]u32{ 1, 2, 3, 0xffffffff, 5 };
    try std.testing.expectEqual(0, try executeWithMemory(@embedFile("fixed.bin"), &words, 0, 0, 0));
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3, 0, 5 }, &words);
}

test "void function stores at a dynamic offset" {
    for (inputs, 0..) |value, index| {
        var words: [8]u32 = @splat(77);
        var expected = words;
        expected[index + 1] = value;
        _ = try executeWithMemory(@embedFile("store.bin"), &words, 4, @intCast(index), value);
        try std.testing.expectEqualSlices(u32, &expected, &words);
    }
}

test "execute compiler output with the SHARC calling convention" {
    const bytes = @embedFile("add.bin");
    try std.testing.expectEqual(12, bytes.len);
    for (inputs) |a| {
        for (inputs) |b| {
            try std.testing.expectEqual(a +% b, try execute(bytes, a, b, 0));
        }
    }
}

test "three arguments, constants and a shared intermediate" {
    const bytes = @embedFile("expression.bin");
    for (inputs) |a| {
        for (inputs) |b| {
            for (inputs) |c| {
                const sum = a +% b;
                const expected = ((sum -% c) ^ (sum & 0x80000001)) | 0x20;
                try std.testing.expectEqual(expected, try execute(bytes, a, b, c));
            }
        }
    }
}

test "early return and signed branch result" {
    for (inputs) |a| {
        for (inputs) |b| {
            const x: i32 = @bitCast(a);
            const y: i32 = @bitCast(b);
            const diff = if (x < y) y -% x else x -% y;
            const expected: i32 = if (x == y) 0 else diff +% 1;
            try std.testing.expectEqual(@as(u32, @bitCast(expected)), try execute(@embedFile("branch.bin"), a, b, 0));
        }
    }
}

test "unsigned ordering across the sign bit" {
    for (inputs) |a| {
        for (inputs) |b| {
            try std.testing.expectEqual(@max(a, b), try execute(@embedFile("unsigned.bin"), a, b, 0));
        }
    }
}

test "while loop with break and continue" {
    for ([_]u32{ 0, 1, 2, 3, 10, 31, 64, 0xffffffff }) |count| {
        for ([_]u32{ 0, 1, 2, 5, 16, 63, 65 }) |limit| {
            const odds = @min(count, limit) / 2;
            try std.testing.expectEqual(odds * odds, try execute(@embedFile("loop.bin"), count, limit, 0));
        }
    }
}

test "nested loops preserve the outer counter" {
    for (0..10) |rows| {
        for (0..10) |columns| {
            const n = @min(rows, columns);
            const expected = n * (n + 1) / 2 + (rows - n) * n;
            try std.testing.expectEqual(@as(u32, @intCast(expected)), try execute(@embedFile("nested.bin"), @intCast(rows), @intCast(columns), 0));
        }
    }
}
