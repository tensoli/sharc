set -eu

root=$PWD
work=$(mktemp -d "${TMPDIR:-/tmp}/sharc.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
zig build install --prefix "$work/install"
cd "$work"
bin="$work/install/bin"
for name in caller callee; do
    "$bin/sharc-zig" build-obj "$root/test/firmware/$name.zig" \
        -target sharc-freestanding -ofmt=elf -femit-bin="$name.o"
done
"$bin/sharc-ld" caller.o callee.o --entry _start_dsp1 \
    --pm-base 0x8100 --dm-base 0xc000 --output app.elf
"$bin/sharc-dis" app.elf > listing.txt
grep -F _start_dsp1 listing.txt
grep -F measure listing.txt
zig test --dep caller.o --dep callee.o -Mroot="$root/src/linker_test.zig" \
    -Mcaller.o=caller.o -Mcallee.o=callee.o
