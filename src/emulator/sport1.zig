pub const receive_irq: u32 = 1 << 11;
const chain_mask: u32 = 0x1ffff;
const pci: u32 = 0x20000;

const Descriptor = struct {
    link: u32,
    address: u32,
};

fn descriptor(dm: []const u32, chain: u32) !Descriptor {
    const end = chain & chain_mask;
    if (end < 3 or end >= dm.len) return error.DataBounds;
    if (chain & ~(chain_mask | pci) != 0 or dm[end - 1] != 1 or dm[end - 2] != 1)
        return error.UnsupportedDescriptor;
    const address = dm[end];
    if (address >= dm.len) return error.DataBounds;
    return .{ .link = dm[end - 3], .address = address };
}

pub fn transfer(dm: []u32, irptl: *u32, input: u32) !u32 {
    if (dm.len <= 0x7b) return error.DataBounds;
    const rx = dm[0x6b];
    const tx = dm[0x7b];
    if (rx & chain_mask == 0 or tx & chain_mask == 0) return error.InactiveChannel;
    const receive = try descriptor(dm, rx);
    const transmit = try descriptor(dm, tx);
    const output = dm[transmit.address];
    dm[receive.address] = input;
    dm[0x6b] = receive.link;
    dm[0x7b] = transmit.link;
    if (rx & pci != 0) irptl.* |= receive_irq;
    return output;
}
