const std = @import("std");
const linker = @import("linker.zig");
const executable = @import("elf/executable.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const cli = @import("cli.zig");

const usage =
    \\Usage: sharc-ld [options] <object>...
    \\
    \\Link SHARC ELF objects into an executable or raw image.
    \\
    \\Required options:
    \\  --entry <symbol>    Exported entry function
    \\  --pm-base <address> Program memory base (word address)
    \\  --dm-base <address> Data memory base (word address)
    \\  --output <file>     Output file (.elf or .bin)
    \\
    \\Options:
    \\  -h, --help          Display this help
    \\
;

const Options = struct {
    inputs: []const []const u8,
    output: []const u8,
    layout: linker.Layout,
    elf: bool,

    fn parse(arena: Allocator, args: []const []const u8, diag: *cli.Diagnostic) !Options {
        var inputs: std.ArrayList([]const u8) = .empty;
        var entry: ?[]const u8 = null;
        var output: ?[]const u8 = null;
        var pm: ?[]const u8 = null;
        var dm: ?[]const u8 = null;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (!std.mem.startsWith(u8, arg, "-")) {
                try inputs.append(arena, arg);
                continue;
            }
            diag.option = arg;
            const slot = if (eql(u8, arg, "--entry"))
                &entry
            else if (eql(u8, arg, "--output"))
                &output
            else if (eql(u8, arg, "--pm-base"))
                &pm
            else if (eql(u8, arg, "--dm-base"))
                &dm
            else
                return error.UnknownOption;
            if (slot.* != null) return error.DuplicateOption;
            slot.* = try cli.Diagnostic.argument(args, &i);
        }
        if (inputs.items.len == 0) return error.MissingInput;
        const path = output orelse return error.MissingOutput;
        diag.value = path;
        const ext = std.fs.path.extension(path);
        if (!eql(u8, ext, ".elf") and !eql(u8, ext, ".bin")) return error.InvalidOutputExtension;
        return .{
            .inputs = inputs.items,
            .output = path,
            .elf = eql(u8, ext, ".elf"),
            .layout = .{
                .entry = entry orelse return error.MissingEntry,
                .pm_base = try diag.number(u24, "--pm-base", pm orelse return error.MissingProgramBase),
                .dm_base = try diag.number(u30, "--dm-base", dm orelse return error.MissingDataBase),
            },
        };
    }
};

fn write(io: std.Io, diag: *cli.Diagnostic, path: []const u8, bytes: []const u8) !void {
    diag.path = path;
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .make_path = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

pub fn main(init: std.process.Init) u8 {
    var diag: cli.Diagnostic = .{ .tool = "sharc-ld" };
    run(init, &diag) catch |err| return diag.report(err);
    return 0;
}

fn run(init: std.process.Init, diag: *cli.Diagnostic) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = (try init.minimal.args.toSlice(arena))[1..];
    if (try cli.help(io, args, usage)) return;
    const opts = try Options.parse(arena, args, diag);
    const objects = try arena.alloc([]const u8, opts.inputs.len);
    const dir = std.Io.Dir.cwd();
    const dm = try std.fmt.allocPrint(arena, "{s}.dm", .{opts.output});
    const map = try std.fmt.allocPrint(arena, "{s}.map.yaml", .{opts.output});
    for (opts.inputs, objects) |path, *bytes| {
        diag.path = path;
        const input = try dir.statFile(io, path, .{});
        for ([_][]const u8{ opts.output, dm, map }, 0..) |out, i| {
            if (opts.elf and i != 0) break;
            diag.path = out;
            const stat = dir.statFile(io, out, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            if (stat.inode == input.inode) return error.OutputIsInput;
        }
        diag.path = path;
        bytes.* = try dir.readFileAlloc(io, path, arena, .limited(0xffffffff));
    }
    if (opts.inputs.len > 1) diag.path = null;
    diag.value = opts.layout.entry;
    const image = try linker.link(arena, objects, opts.layout);
    if (opts.elf) return write(io, diag, opts.output, try executable.encode(arena, image));
    if (image.data.len != 0) try write(io, diag, dm, image.data);
    if (image.exports.count() > 1) try write(io, diag, map, try image.exportMap(arena));
    try write(io, diag, opts.output, image.code);
}

test "linker requires distinct, bounded placement options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const args = [_][]const u8{ "a.o", "b.o", "--entry", "start", "--output", "app.bin", "--dm-base", "0xc000", "--pm-base", "0x8100" };
    var diag: cli.Diagnostic = .{ .tool = "sharc-ld" };
    const opts = try Options.parse(arena.allocator(), &args, &diag);
    try std.testing.expectEqual(2, opts.inputs.len);
    try std.testing.expectEqual(0x8100, opts.layout.pm_base);
    try std.testing.expectEqual(0xc000, opts.layout.dm_base);
    try std.testing.expectError(error.DuplicateOption, Options.parse(arena.allocator(), &(args ++ .{ "--entry", "x" }), &diag));
    try std.testing.expectError(error.MissingProgramBase, Options.parse(arena.allocator(), args[0..8], &diag));
}
