const std = @import("std");

test "48-bit instruction storage" {
    const word: u48 = 0x1234_5678_9abc;
    var bytes: [6]u8 = undefined;
    std.mem.writeInt(u48, &bytes, word, .big);
    try std.testing.expectEqual(word, std.mem.readInt(u48, &bytes, .big));
}
