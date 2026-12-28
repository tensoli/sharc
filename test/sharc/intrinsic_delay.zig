const sharc = @import("std").sharc;

export fn delay(start: u32, limit: u32) u32 {
    var i = start;
    while (i < limit) : (i +%= 1) sharc.nop();
    return i;
}
