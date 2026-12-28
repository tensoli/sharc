pub const Bus = struct {
    context: *anyopaque,
    access: *const fn (*anyopaque, u32, ?u32) anyerror!?u32,
};
