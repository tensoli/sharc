pub const Instruction = @import("isa/instruction.zig").Instruction;
pub const Cpu = @import("emulator/cpu.zig").Cpu;
pub const simulation = @import("simulation/system.zig");
pub const prom = @import("loader/prom.zig");
pub const decodeLoader = @import("loader/stream.zig").decode;
pub const linker = @import("linker.zig");
pub const Object = @import("elf/Object.zig");
pub const executable = @import("elf/executable.zig");
pub const placement = @import("placement.zig");

test {
    _ = simulation;
    _ = placement;
    _ = @import("linker.zig");
    _ = @import("sharc_ld.zig");
    _ = @import("sharc_dis.zig");
    _ = @import("elf/program.zig");
    _ = @import("loader/prom.zig");
    _ = @import("loader/stream.zig");
    _ = @import("loader/runtime.zig");
    _ = @import("isa/word.zig");
    _ = @import("isa/instruction.zig");
    _ = @import("emulator/cpu.zig");
}
