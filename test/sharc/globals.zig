var counter: u32 = 7;

pub export fn next() u32 {
    counter +%= 1;
    return counter;
}
