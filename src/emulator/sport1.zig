pub const receive_irq: u32 = 1 << 11;
const chain_mask: u32 = 0x1ffff;
const pci: u32 = 0x20000;

const Descriptor = struct {
    link: u32,
    address: u32,
};

fn read(dm: []const u32, index: usize) u32 {
    return @atomicLoad(u32, &dm[index], .acquire);
}

fn descriptor(dm: []const u32, chain: u32) !Descriptor {
    const end = chain & chain_mask;
    if (end < 3 or end >= dm.len) return error.DataBounds;
    if (chain & ~(chain_mask | pci) != 0 or read(dm, end - 1) != 1 or read(dm, end - 2) != 1)
        return error.UnsupportedDescriptor;
    const address = read(dm, end);
    if (address >= dm.len) return error.DataBounds;
    return .{ .link = read(dm, end - 3), .address = address };
}

pub fn transfer(dm: []u32, irptl: *u32, input: u32) !u32 {
    if (dm.len <= 0x7b) return error.DataBounds;
    const rx = read(dm, 0x6b);
    const tx = read(dm, 0x7b);
    if (rx & chain_mask == 0 or tx & chain_mask == 0) return error.InactiveChannel;
    const receive = try descriptor(dm, rx);
    const transmit = try descriptor(dm, tx);
    const output = read(dm, transmit.address);
    @atomicStore(u32, &dm[receive.address], input, .release);
    @atomicStore(u32, &dm[0x6b], receive.link, .release);
    @atomicStore(u32, &dm[0x7b], transmit.link, .release);
    if (rx & pci != 0) irptl.* |= receive_irq;
    return output;
}
