const std = @import("std");
const linker = @import("linker.zig");
const executable = @import("elf/executable.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

const Options = struct {
    inputs: []const []const u8,
    output: []const u8,
    layout: linker.Layout,
    elf: bool,

    fn parse(arena: Allocator, args: []const []const u8) !Options {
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
            i += 1;
            if (i == args.len or args[i].len == 0 or std.mem.startsWith(u8, args[i], "--")) return error.MissingArgument;
            slot.* = args[i];
        }
        if (inputs.items.len == 0) return error.MissingInput;
        const path = output orelse return error.MissingOutput;
        const ext = std.fs.path.extension(path);
        if (!eql(u8, ext, ".elf") and !eql(u8, ext, ".bin")) return error.InvalidOutputExtension;
        return .{
            .inputs = inputs.items,
            .output = path,
            .elf = eql(u8, ext, ".elf"),
            .layout = .{
                .entry = entry orelse return error.MissingEntry,
                .pm_base = try std.fmt.parseUnsigned(u24, pm orelse return error.MissingProgramBase, 0),
                .dm_base = try std.fmt.parseUnsigned(u30, dm orelse return error.MissingDataBase, 0),
            },
        };
    }
};

fn write(io: std.Io, path: []const u8, bytes: []const u8) !void {
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .make_path = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const opts = try Options.parse(arena, (try init.minimal.args.toSlice(arena))[1..]);
    const objects = try arena.alloc([]const u8, opts.inputs.len);
    const dir = std.Io.Dir.cwd();
    const dm = try std.fmt.allocPrint(arena, "{s}.dm", .{opts.output});
    const map = try std.fmt.allocPrint(arena, "{s}.map.yaml", .{opts.output});
    for (opts.inputs, objects) |path, *bytes| {
        const input = try dir.statFile(io, path, .{});
        for ([_][]const u8{ opts.output, dm, map }, 0..) |out, i| {
            if (opts.elf and i != 0) break;
            const stat = dir.statFile(io, out, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            if (stat.inode == input.inode) return error.OutputIsInput;
        }
        bytes.* = try dir.readFileAlloc(io, path, arena, .limited(0xffffffff));
    }
    const image = try linker.link(arena, objects, opts.layout);
    if (opts.elf) return write(io, opts.output, try executable.encode(arena, image));
    if (image.data.len != 0) try write(io, dm, image.data);
    if (image.exports.count() > 1) try write(io, map, try image.exportMap(arena));
    try write(io, opts.output, image.code);
}

test "linker requires distinct, bounded placement options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const args = [_][]const u8{ "a.o", "b.o", "--entry", "start", "--output", "app.bin", "--dm-base", "0xc000", "--pm-base", "0x8100" };
    const opts = try Options.parse(arena.allocator(), &args);
    try std.testing.expectEqual(2, opts.inputs.len);
    try std.testing.expectEqual(0x8100, opts.layout.pm_base);
    try std.testing.expectEqual(0xc000, opts.layout.dm_base);
    try std.testing.expectError(error.DuplicateOption, Options.parse(arena.allocator(), &(args ++ .{ "--entry", "x" })));
    try std.testing.expectError(error.MissingProgramBase, Options.parse(arena.allocator(), args[0..8]));
}
