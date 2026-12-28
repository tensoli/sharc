pub const Relocation = enum(u8) { dm32 = 12, pcrel24 = 15 };
pub const Code = enum { text, internal, @"vectors.sport1", @"vectors.irq2" };
