const generic = @import("generic.zig");
const Cpu = @import("../Target.zig").Cpu;

pub const Feature = generic.Feature;
pub const featureSet = generic.featureSet;
pub const featureSetHas = generic.featureSetHas;
pub const featureSetHasAny = generic.featureSetHasAny;
pub const featureSetHasAll = generic.featureSetHasAll;
pub const all_features = generic.all_features;

pub const cpu = struct {
    pub const adsp21065l: Cpu.Model = .{
        .name = "adsp21065l",
        .llvm_name = null,
        .features = featureSet(&.{}),
    };
};
