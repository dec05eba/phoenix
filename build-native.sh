#!/usr/bin/env bash
# Standalone Linux/X11 build for this source-only archive. No Xephyr required.
set -euo pipefail
cd -- "$(dirname -- "$0")"
zig_bin=${ZIG:-zig}
if ! command -v "$zig_bin" >/dev/null; then
    echo 'Missing Zig. Install the original project toolchain (0.17-series, including its C translator), or set ZIG=/path/to/zig.' >&2
    exit 2
fi
version=$("$zig_bin" version)
case "$version" in
    0.17.*) ;;
    *) echo "Zig $version is not the expected 0.17-series toolchain (source uses new reflection and @backingInt)." >&2; exit 2;;
esac
command -v pkg-config >/dev/null || { echo 'Missing pkg-config' >&2; exit 2; }
packages=(gl egl xkbcommon xcb xcb-xkb libdrm gbm)
missing=()
for package in "${packages[@]}"; do
    pkg-config --exists "$package" || missing+=("$package")
done
if ((${#missing[@]})); then
    printf 'Missing development pkg-config modules: %s\n' "${missing[*]}" >&2
    echo 'Debian/Ubuntu: sudo apt install pkg-config libgl-dev libegl-dev libxkbcommon-dev libxcb1-dev libxcb-xkb-dev libdrm-dev libgbm-dev' >&2
    exit 2
fi
# System paths from pkg-config; Linux dev package paths normally contain no spaces.
read -r -a cflags <<< "$(pkg-config --cflags "${packages[@]}")"
read -r -a libs <<< "$(pkg-config --libs "${packages[@]}")"
mkdir -p .native-build zig-out/bin
printf 'pub const compiz = false;\n' > .native-build/config.zig
if [[ -n ${PHOENIX_C_MODULE:-} ]]; then
    c_module=$(realpath "$PHOENIX_C_MODULE")
    [[ -f "$c_module" ]] || { echo "Missing C module: $c_module" >&2; exit 2; }
else
    c_module=.native-build/c.zig
    echo 'Translating C headers...'
    # Use a matching pre-generated C module if the compiler packages translation separately.
    if ! "$zig_bin" translate-c -lc "${cflags[@]}" src/c.h > .native-build/c.zig.tmp; then
        rm -f .native-build/c.zig.tmp
        echo 'C translation failed. Use the original project build or set PHOENIX_C_MODULE to a compatible translated src/c.h module.' >&2
        exit 1
    fi
    mv .native-build/c.zig.tmp "$c_module"
fi
opt=${PHOENIX_OPTIMIZE:-ReleaseSafe}
echo "Building Phoenix with Zig $version ($opt)..."
"$zig_bin" build-exe -O "$opt" -lc "${libs[@]}" --name phoenix \
    --dep c --dep config -Mroot=src/main.zig -Mc="$c_module" -Mconfig=.native-build/config.zig \
    -femit-bin=zig-out/bin/phoenix
printf 'Built %s/zig-out/bin/phoenix\n' "$PWD"
