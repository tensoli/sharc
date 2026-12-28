const std = @import("std");
const program = @import("elf/program.zig");
const dis = @import("isa/disassembly.zig");
const listing = @import("listing.zig");
const prom = @import("loader/prom.zig");
const cli = @import("cli.zig");

const usage =
    \\Usage: sharc-dis [options] <file>
    \\
    \\Disassemble SHARC ELF executables and PROM loaders.
    \\
    \\Options:
    \\  --processor <id>   Select processor (0–6)
    \\  --start <address>  Start address (inclusive)
    \\  --end <address>    End address (exclusive)
    \\  -h, --help         Display this help
    \\
;

const Options = struct {
    path: []const u8,
    start: u32,
    end: u32,
    processor: ?u8,
    full: bool,

    fn parse(args: []const []const u8, diag: *cli.Diagnostic) !Options {
        var path: ?[]const u8 = null;
        var start: ?u32 = null;
        var end: ?u32 = null;
        var processor: ?u32 = null;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            diag.value = arg;
            if (!std.mem.startsWith(u8, arg, "-")) {
                if (path != null) return error.MultipleInputs;
                path = arg;
                continue;
            }
            diag.option = arg;
            const field = if (std.mem.eql(u8, arg, "--start")) &start else if (std.mem.eql(u8, arg, "--end")) &end else if (std.mem.eql(u8, arg, "--processor")) &processor else return error.UnknownOption;
            if (field.* != null) return error.DuplicateOption;
            const value = try cli.Diagnostic.argument(args, &i);
            field.* = try diag.number(u32, arg, value);
            if (field == &processor and field.*.? > 6) return error.InvalidProcessor;
            if ((field == &start and field.*.? >= 0x1000000) or (field == &end and field.*.? > 0x1000000)) return error.InvalidNumber;
        }
        const lo = start orelse 0;
        const hi = end orelse 0x1000000;
        if (lo >= hi or hi > 0x1000000) return error.InvalidRange;
        return .{ .path = path orelse return error.MissingInput, .start = lo, .end = hi, .processor = if (processor) |id| @intCast(id) else null, .full = start == null and end == null };
    }
};

fn list(out: *std.Io.Writer, opts: Options, index: *listing.Index, segments: []const listing.Segment) !void {
    try index.scan(segments);
    for (segments) |seg| {
        var pc = @max(opts.start, seg.base);
        const end = @min(opts.end, seg.base + seg.code.len / 6);
        while (pc < end) : (pc += 1) {
            const word = seg.word(pc);
            try index.label(out, pc);
            try out.print("{X:0>6}  {X:0>12}  ", .{ pc, word });
            if (index.isData(pc)) {
                try out.writeAll(if (pc == index.heap.? + 3) "seg_heap" else ".data");
            } else try dis.write(out, @intCast(pc), word);
            try out.writeByte('\n');
        }
    }
    if (opts.full) try index.references(out);
}

pub fn main(init: std.process.Init) u8 {
    var diag: cli.Diagnostic = .{ .tool = "sharc-dis" };
    run(init, &diag) catch |err| return diag.report(err);
    return 0;
}

fn run(init: std.process.Init, diag: *cli.Diagnostic) !void {
    const arena = init.arena.allocator();
    const args = (try init.minimal.args.toSlice(arena))[1..];
    if (try cli.help(init.io, args, usage)) return;
    const opts = try Options.parse(args, diag);
    diag.path = opts.path;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, opts.path, arena, .limited(0xffffffff));
    var buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    if (std.mem.startsWith(u8, bytes, std.elf.MAGIC)) {
        if (opts.processor != null) return error.ProcessorRequiresLoader;
        const segments = try program.segments(arena, bytes);
        var index: listing.Index = .{ .arena = arena };
        try program.symbols(bytes, &index);
        try list(out, opts, &index, segments);
    } else {
        const images = try prom.parse(arena, bytes);
        var found = false;
        for (images) |image| {
            if (opts.processor) |id| {
                if (id != image.processor) continue;
            } else try out.print("Program {d}\n", .{image.processor});
            found = true;
            var index: listing.Index = .{ .arena = arena };
            try @import("loader/runtime.zig").identify(&index, image.segments);
            if (opts.full) try image.map(out);
            try list(out, opts, &index, image.segments);
            if (opts.full) try image.pointers(out);
        }
        if (!found) {
            diag.value = try std.fmt.allocPrint(arena, "{d}", .{opts.processor.?});
            return error.ProcessorNotFound;
        }
    }
    try stdout.interface.flush();
}

test "exclusive word range in little endian code" {
    var diag: cli.Diagnostic = .{ .tool = "sharc-dis" };
    const opts = try Options.parse(&.{ "app.elf", "--end", "0x8102", "--start", "33025" }, &diag);
    var buffer: [128]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    var code: [18]u8 = @splat(0);
    std.mem.writeInt(u48, code[6..12], 0x0f0c00000080, .little);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var index: listing.Index = .{ .arena = arena.allocator() };
    try list(&out, opts, &index, &.{.{ .base = 0x8100, .code = &code }});
    try std.testing.expectEqualStrings("008101  0F0C00000080  R12 = 0x80\n", out.buffered());
    try std.testing.expectError(error.InvalidRange, Options.parse(&.{ "app.elf", "--end", "0" }, &diag));
    try std.testing.expectError(error.DuplicateOption, Options.parse(&.{ "app.elf", "--start", "0", "--start", "1" }, &diag));
}
