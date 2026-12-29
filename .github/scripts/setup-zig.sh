set -eu

version=0.17.1
case "$(uname -s)-$(uname -m)" in
    Linux-x86_64)
        target=x86_64-linux
        digest=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
        ;;
    Darwin-arm64)
        target=aarch64-macos
        digest=75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d
        ;;
    *) exit 1 ;;
esac

prefix=$(mktemp -d "$RUNNER_TEMP/zig.XXXXXXXX")
archive="$prefix/zig.tar.xz"
channel=${1:-pinned}
case "$channel" in
    pinned)
        url="https://ziglang.org/download/$version/zig-$target-$version.tar.xz"
        ;;
    latest-stable|master|patch-compatibility)
        index="$prefix/index.json"
        curl -fsSL --retry 3 --retry-all-errors https://ziglang.org/download/index.json -o "$index"
        key=master
        if [ "$channel" = latest-stable ]; then
            key=$(jq -er 'keys | map(select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))) | max_by(split(".") | map(tonumber))' "$index")
        elif [ "$channel" = patch-compatibility ]; then
            target=src
        fi
        version=$(jq -er --arg k "$key" '.[$k].version // $k' "$index")
        url=$(jq -er --arg k "$key" --arg t "$target" '.[$k][$t].tarball' "$index")
        digest=$(jq -er --arg k "$key" --arg t "$target" '.[$k][$t].shasum' "$index")
        ;;
    *) exit 1 ;;
esac
echo "Zig $version ($target)"
curl -fsSL --retry 3 --retry-all-errors "$url" -o "$archive"
printf '%s  %s\n' "$digest" "$archive" | shasum -a 256 -c -
tar -xJf "$archive" -C "$prefix" --strip-components=1
if [ "$channel" = patch-compatibility ]; then
    patch --dry-run -f -F 0 -d "$prefix" -p1 < patches/zig-0.17.1.patch
    exit 0
fi
test "$("$prefix/zig" version)" = "$version"
echo "$prefix" >> "$GITHUB_PATH"
