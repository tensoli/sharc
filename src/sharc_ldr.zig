const std = @import("std");
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = (try init.minimal.args.toSlice(arena))[1..];
    if (try @import("cli.zig").help(init.io, args, "Usage: sharc-ldr <input.ldr> --output <output.bin>\n")) return;
    if (args.len != 3 or !std.mem.eql(u8, args[1], "--output") or !std.mem.endsWith(u8, args[2], ".bin")) return error.InvalidArguments;
    const cwd = std.Io.Dir.cwd();
    const bytes = try @import("loader/stream.zig").decode(arena, try cwd.readFileAlloc(init.io, args[0], arena, .limited(1 << 28)));
    _ = try @import("loader/prom.zig").parseBinary(arena, bytes);
    const out = try cwd.createFile(init.io, args[2], .{ .exclusive = true });
    defer out.close(init.io);
    try out.writeStreamingAll(init.io, bytes);
}
