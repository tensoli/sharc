noinline fn mix(a: u32, b: u32) u32 {
    return (a ^ b) +% 1;
}

pub export fn pressure(src: [*]const volatile u32, key: u32) u32 {
    if (key == 0) return 7;
    const a = src[0];
    const b = src[1];
    const c = src[2];
    const d = src[3];
    const e = src[4];
    const f = src[5];
    const g = src[6];
    const h = src[7];
    const i = src[8];
    const j = src[9];
    const k = src[10];
    const l = src[11];
    const m = src[12];
    const n = src[13];
    const o = src[14];
    const p = src[15];
    const q = src[16];
    const r = src[17];
    const seed = if (key > 5) mix(r, key) else q ^ key;
    return seed +% a +% b +% c +% d +% e +% f +% g +% h +% i +% j +% k +% l +% m +% n +% o +% p +% q +% r;
}
