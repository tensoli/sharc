set -eu
out=$1
zig=$2
archive=$3/zig-0.17.1.tar.xz
overlay=$4
patch=$5
isa=$6
format=$7
version=0.17.1
digest=1e89bf06610b769a8c77676c6c8d54b093a0db60f4891f2f91014829012f0e24
mkdir -p "$out" "$(dirname "$archive")"
work=$(mktemp -d "$out/source.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
if [ ! -f "$archive" ]; then
    curl -fsSL "https://ziglang.org/download/$version/zig-$version.tar.xz" -o "$archive.$$"
    mv "$archive.$$" "$archive"
fi
if command -v sha256sum >/dev/null; then
    actual=$(sha256sum < "$archive")
else
    actual=$(shasum -a 256 < "$archive")
fi
[ "${actual%% *}" = "$digest" ] || { echo "Invalid Zig source archive: $archive" >&2; exit 1; }
tar -xJf "$archive" -C "$work" --strip-components=1
patch -s -d "$work" -p1 < "$patch"
cp -R "$overlay/src" "$overlay/lib" "$work/"
cp "$isa" "$work/src/codegen/sharc/instruction.zig"
cp "$format" "$work/src/link/Sharc/format.zig"
prefix=$(cd "$out" && pwd)
set -- --prefix "$prefix" -Dversion-string="$version+sharc" -Denable-llvm=false -Dno-langref
if [ "${RUNNER_OS:-}" = macOS ]; then
    set -- "$@" --maxrss 8000000000 -j1
fi
(cd "$work" && "$zig" build "$@")
mv "$out/bin/zig" "$out/bin/sharc-zig"
