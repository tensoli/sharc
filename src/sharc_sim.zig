const std = @import("std");
const sim = @import("simulation/system.zig");
const cli = @import("cli.zig");
const prom = @import("loader/prom.zig");
const elf = @import("elf/program.zig");
const eq = std.mem.eql;

pub fn main(init: std.process.Init) u8 {
    var diag: cli.Diagnostic = .{ .tool = "sharc-sim" };
    run(init, &diag) catch |err| return diag.report(err);
    return 0;
}

fn run(init: std.process.Init, d: *cli.Diagnostic) !void {
    const a = init.arena.allocator();
    const args = (try init.minimal.args.toSlice(a))[1..];
    if (try cli.help(init.io, args, "Usage: sharc-sim <file> [--processor id] [--cycles n] [--break address|symbol] [--trace] [--profile]\n")) return;
    var limit: u64 = 1000000;
    var processor: ?u8 = null;
    var stop: ?[]const u8 = null;
    var trace = false;
    var profile = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        d.option = arg;
        if (eq(u8, arg, "--trace")) trace = true else if (eq(u8, arg, "--profile")) profile = true else if (eq(u8, arg, "--cycles")) limit = try d.number(u64, arg, try cli.Diagnostic.argument(args, &i)) else if (eq(u8, arg, "--processor")) processor = try d.number(u8, arg, try cli.Diagnostic.argument(args, &i)) else if (eq(u8, arg, "--break")) stop = try cli.Diagnostic.argument(args, &i) else if (std.mem.startsWith(u8, arg, "-")) return error.UnknownOption else if (d.path == null) d.path = arg else {
            d.value = arg;
            return error.MultipleInputs;
        }
    }
    const path = d.path orelse return error.MissingInput;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, path, a, .limited(1 << 28));
    var index: @import("listing.zig").Index = .{ .arena = a };
    var cpu = if (std.mem.startsWith(u8, bytes, std.elf.MAGIC)) blk: {
        if (processor != null) return error.ProcessorRequiresLoader;
        const loaded = try sim.loadElf(a, bytes, .{});
        try elf.symbols(bytes, &index);
        break :blk loaded;
    } else blk: {
        const images = if (std.mem.endsWith(u8, path, ".bin")) try prom.parseBinary(a, bytes) else try prom.parse(a, bytes);
        for (images) |image| if (processor == null or image.processor == processor.?) break :blk try sim.loadProm(a, image, .{});
        return error.ProcessorNotFound;
    };
    const breakpoint: ?u24 = if (stop) |s| std.fmt.parseUnsigned(u24, s, 0) catch blk: {
        var it = index.names.iterator();
        while (it.next()) |e| if (eq(u8, e.value_ptr.*, s)) break :blk @intCast(e.key_ptr.*);
        return error.UnknownSymbol;
    } else null;
    var buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const w = &stdout.interface;
    defer w.flush() catch {};
    var clock: sim.scheduler.Clock = .{};
    const pm = cpu.extended.?.pm;
    const counts = try a.alloc(u64, if (profile) pm.len else 0);
    @memset(counts, 0);
    errdefer std.debug.print("pc=0x{x} cycles={d}\n", .{ cpu.pc, cpu.cycles });
    while (!cpu.idle and cpu.cycles < limit and cpu.pc != breakpoint) {
        const pc = cpu.pc;
        if (pc >= pm.len) return error.ProgramBounds;
        if (trace) {
            try w.print("{X:0>6}  ", .{pc});
            try @import("isa/disassembly.zig").write(w, pc, pm[pc]);
            try w.writeByte('\n');
        }
        const before = cpu.cycles;
        try clock.step(&cpu);
        if (profile) counts[pc] += cpu.cycles - before;
    }
    for (counts, 0..) |n, pc| if (n != 0) {
        try w.print("0x{x} {d}\n", .{ pc, n });
    };
    try w.print("{s} pc=0x{x} cycles={d}\n", .{ if (cpu.idle) "idle" else if (cpu.pc == breakpoint) "break" else "limit", cpu.pc, cpu.cycles });
    try w.flush();
}
