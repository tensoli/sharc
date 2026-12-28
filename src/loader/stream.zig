const std = @import("std");
const Allocator = std.mem.Allocator;

fn intel(arena: Allocator, text: []const u8) ![]const u8 {
    var lines = std.mem.tokenizeAny(u8, text, " \t\r\n");
    var bytes: std.ArrayList(u8) = .empty;
    var base: u32 = 0;
    while (lines.next()) |line| {
        if (line[0] != ':' or line.len < 11 or line.len > 521 or line.len % 2 == 0) return error.InvalidHexRecord;
        var buffer: [260]u8 = undefined;
        const record = try std.fmt.hexToBytes(&buffer, line[1..]);
        var sum: u8 = 0;
        for (record) |b| sum +%= b;
        const data = record[4 .. record.len - 1];
        if (sum != 0 or data.len != record[0]) return error.InvalidHexRecord;
        const addr = std.mem.readInt(u16, record[1..3], .big);
        switch (record[3]) {
            0 => {
                if (base + addr != bytes.items.len) return error.DiscontinuousHex;
                try bytes.appendSlice(arena, data);
            },
            1 => {
                if (addr != 0 or data.len != 0 or lines.next() != null) return error.InvalidHexRecord;
                return bytes.items;
            },
            4 => {
                if (addr != 0 or data.len != 2) return error.InvalidHexRecord;
                base = @as(u32, std.mem.readInt(u16, data[0..2], .big)) << 16;
            },
            else => return error.UnsupportedHexRecord,
        }
    }
    return error.MissingHexEnd;
}

pub fn decode(arena: Allocator, text: []const u8) ![]const u8 {
    var tokens = std.mem.tokenizeAny(u8, text, " \t\r\n");
    const first = tokens.peek() orelse return error.EmptyLoader;
    if (first[0] == ':') {
        const bytes = try intel(arena, text);
        if (bytes.len % 6 != 0) return error.IncompleteWord;
        return bytes;
    }
    var bytes: std.ArrayList(u8) = .empty;
    while (tokens.next()) |token| {
        const digits = if (std.mem.startsWith(u8, token, "0x") or std.mem.startsWith(u8, token, "0X")) token[2..] else token;
        if (digits.len == 0 or digits.len > 4) return error.InvalidHalfword;
        for (digits) |c| if (!std.ascii.isHex(c)) return error.InvalidHalfword;
        std.mem.writeInt(u16, try bytes.addManyAsArray(arena, 2), try std.fmt.parseUnsigned(u16, digits, 16), .little);
    }
    if (bytes.items.len % 6 != 0) return error.IncompleteWord;
    return bytes.items;
}

test "equivalent loader encodings and invalid records" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const expected = try decode(a, "0x0201 0403 0605");
    try std.testing.expectEqualSlices(u8, expected, try decode(a, ":020000040000FA\n:06000000010203040506E5\n:00000001FF"));
    try std.testing.expectError(error.IncompleteWord, decode(a, "0001"));
    try std.testing.expectError(error.InvalidHexRecord, decode(a, ":020000040000FB"));
    try std.testing.expectError(error.DiscontinuousHex, decode(a, ":0100010000FE"));
    try std.testing.expectError(error.MissingHexEnd, decode(a, ":020000040000FA"));
}
