const std = @import("std");
const Allocator = std.mem.Allocator;
const Segment = @import("../listing.zig").Segment;
const stream = @import("stream.zig");

pub const Image = struct {
    processor: u8,
    segments: []const Segment,
    data: []const DataBlock,

    pub fn map(self: Image, out: *std.Io.Writer) !void {
        try out.writeAll("PM");
        for (self.segments) |s| try out.print(" {X:0>6}-{X:0>6}", .{ s.base, s.base + s.code.len / 6 - 1 });
        try out.writeByte('\n');
        for ([_]bool{ false, true }) |zero| {
            var first = true;
            for (self.data) |block| {
                if ((block.payload.len == 0) != zero) continue;
                if (first) try out.writeAll(if (zero) "DM zero" else "DM initialized");
                first = false;
                try out.print(" {X:0>6}-{X:0>6}", .{ block.addr, block.addr + (block.count - 1) });
            }
            if (!first) try out.writeByte('\n');
        }
    }

    pub fn pointers(self: Image, out: *std.Io.Writer) !void {
        for (self.data) |block| {
            for (0..block.payload.len / 6) |i| {
                const value: u32 = @intCast(word(block.payload, i) >> 16);
                for (self.segments) |s| {
                    if (value >= s.base and value - s.base < s.code.len / 6) {
                        try out.print("DM {X:0>6} -> PM? {X:0>6}\n", .{ block.addr + i, value });
                        break;
                    }
                }
            }
        }
    }
};

const DataBlock = struct { addr: u32, count: u32, payload: []const u8 };

fn word(bytes: []const u8, index: usize) u48 {
    return std.mem.readInt(u48, bytes[index * 6 ..][0..6], .little);
}

fn blocks(arena: Allocator, data: []const u8, processor: u8) !Image {
    var segments: std.ArrayList(Segment) = .empty;
    var dm: std.ArrayList(DataBlock) = .empty;
    var total: usize = 0;
    var external: std.ArrayList(u32) = .empty;
    var base: u32 = 0;
    var pos: usize = 0;
    const length = data.len / 6;
    while (pos + 2 <= length) {
        const tag = word(data, pos);
        const header = word(data, pos + 1);
        pos += 2;
        const addr: u32 = @intCast(header >> 16);
        const count: usize = @as(u16, @truncate(header));
        const size: usize = switch (tag) {
            0 => 256,
            2, 8, 10 => 0,
            5, 12, 14 => count,
            else => return error.UnsupportedBlock,
        };
        if (size > length - pos) return error.TruncatedBlock;
        const payload = data[pos * 6 ..][0 .. size * 6];
        pos += size;
        if (tag == 10 or tag == 14 or tag == 8 or tag == 12) {
            total += count;
            if (total > 2 * 0x1000000) return error.InvalidProgramSegment;
        }
        if (tag == 0) {
            if (pos != length) return error.TrailingLoaderData;
            try segments.append(arena, .{ .base = 0x8000, .code = payload });
            if (external.items.len != 0) {
                if (external.items.len % 2 != 0) return error.IncompleteExternalPair;
                const code = try arena.alloc(u8, external.items.len / 2 * 6);
                for (0..external.items.len / 2) |i| {
                    const low = external.items[2 * i];
                    if (low > 0xffff) return error.InvalidExternalPair;
                    const value = (@as(u48, external.items[2 * i + 1]) << 16) | low;
                    std.mem.writeInt(u48, code[i * 6 ..][0..6], value, .little);
                }
                try segments.append(arena, .{ .base = base, .code = code });
            }
            return .{ .processor = processor, .segments = try Segment.ordered(segments.items), .data = dm.items };
        }
        if (count == 0) continue;
        switch (tag) {
            2, 5 => {
                if (count - 1 > 0xffffffff - addr) return error.InvalidDataRange;
                try dm.append(arena, .{ .addr = addr, .count = @intCast(count), .payload = payload });
            },
            8, 12 => {
                if (external.items.len == 0) base = addr;
                if (addr > 0xffffff or addr != base + external.items.len or count > 0x1000000 - addr) return error.InvalidExternalRange;
                const values = try external.addManyAsSlice(arena, count);
                for (values, 0..) |*v, i| v.* = if (tag == 8) 0 else @intCast(word(payload, i) >> 16);
            },
            10, 14 => {
                if (addr > 0xffffff or count > 0x1000000 - addr) return error.InvalidProgramSegment;
                const code = if (tag == 10) blk: {
                    const zeros = try arena.alloc(u8, count * 6);
                    @memset(zeros, 0);
                    break :blk zeros;
                } else payload;
                try segments.append(arena, .{ .base = addr, .code = code });
            },
            else => unreachable,
        }
    }
    return error.MissingResetPage;
}

pub fn parse(arena: Allocator, text: []const u8) ![]const Image {
    return parseBinary(arena, try stream.decode(arena, text));
}

pub fn parseBinary(arena: Allocator, bytes: []const u8) ![]const Image {
    if (bytes.len % 6 != 0) return error.IncompleteWord;
    if (bytes.len <= 263 * 6) return error.TruncatedDirectory;
    var offsets: [7]usize = @splat(0);
    for (&offsets, 0..) |*offset, id| {
        const entry = word(bytes, 256 + id);
        if (entry & 0xffff != id) return error.InvalidDirectory;
        if (entry == id) continue;
        if (entry >> 47 != 1) return error.InvalidDirectory;
        offset.* = @intCast((entry >> 16) & 0x7fffffff);
        if (offset.* < 263 * 6 or offset.* >= bytes.len or offset.* % 6 != 0) return error.InvalidDirectory;
    }
    var images: std.ArrayList(Image) = .empty;
    var first = bytes.len;
    for (offsets, 0..) |start, id| {
        if (start == 0) continue;
        first = @min(first, start);
        var end = bytes.len;
        for (offsets, 0..) |other, j| {
            if (j != id and other == start) return error.DuplicateProgram;
            if (other > start) end = @min(other, end);
        }
        try images.append(arena, try blocks(arena, bytes[start..end], @intCast(id)));
    }
    if (first != 263 * 6) return error.InvalidDirectory;
    return images.items;
}

test "restore external instruction split across initialized and zero blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var data: [(5 + 2 + 256) * 6]u8 = @splat(0);
    const header = [_]u48{ 8, 0x400000001, 12, 0x400010001, 0x063e00000000 };
    for (header, 0..) |v, i| std.mem.writeInt(u48, data[i * 6 ..][0..6], v, .little);
    const result = (try blocks(arena.allocator(), &data, 1)).segments;
    try std.testing.expectEqual(0x40000, result[1].base);
    try std.testing.expectEqual(0x063e00000000, word(result[1].code, 0));
    try std.testing.expectError(error.TruncatedBlock, blocks(arena.allocator(), data[0 .. data.len - 6], 1));
}

test "processor directory uses byte offsets and actual IDs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var bytes: [(263 + 258) * 6]u8 = @splat(0);
    for (0..7) |id| std.mem.writeInt(u48, bytes[(256 + id) * 6 ..][0..6], @intCast(id), .little);
    std.mem.writeInt(u48, bytes[260 * 6 ..][0..6], 0x8000062a0004, .little);
    var text = std.Io.Writer.Allocating.init(alloc);
    for (0..bytes.len / 2) |i| try text.writer.print("{x} ", .{std.mem.readInt(u16, bytes[i * 2 ..][0..2], .little)});
    const images = try parse(alloc, text.written());
    try std.testing.expectEqual(1, images.len);
    try std.testing.expectEqual(4, images[0].processor);
    try std.testing.expectEqual(0x8000, images[0].segments[0].base);
    try std.testing.expectError(error.TrailingLoaderData, parse(alloc, try std.mem.concat(alloc, u8, &.{ text.written(), "0 0 0" })));
}
