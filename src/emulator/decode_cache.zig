const std = @import("std");
const Instruction = @import("../isa/instruction.zig").Instruction;

const Entry = struct {
    word: u64,
    inst: Instruction,
};
const Page = [256]Entry;

pub const Cache = struct {
    arena: std.mem.Allocator,
    pages: []?*Page,

    pub fn init(arena: std.mem.Allocator, words: usize) !Cache {
        const pages = try arena.alloc(?*Page, words / 256 + @intFromBool(words % 256 != 0));
        @memset(pages, null);
        return .{ .arena = arena, .pages = pages };
    }

    fn populate(self: *Cache, slot: *?*Page) ?*Page {
        const page = self.arena.create(Page) catch return null;
        for (page) |*entry| entry.word = std.math.maxInt(u64);
        slot.* = page;
        return page;
    }

    pub inline fn decode(self: *Cache, pc: u24, word: u48) !Instruction {
        const index = pc >> 8;
        if (index >= self.pages.len) return Instruction.decode(word);
        const slot = &self.pages[index];
        const page = slot.* orelse self.populate(slot) orelse return Instruction.decode(word);
        const entry = &page[pc & 255];
        if (entry.word != word) {
            entry.inst = try Instruction.decode(word);
            entry.word = word;
        }
        return entry.inst;
    }
};
