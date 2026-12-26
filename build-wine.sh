#!/usr/bin/env bash
# Build the Winlator branch of Wine (32-bit + 64-bit, WoW64) on x86_64 Ubuntu 24.04.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: build-wine.sh [options] [-- extra configure arguments]

  -s, --source DIR    build an existing checkout instead of downloading one
  -b, --branch NAME   branch to download (default: Winlator)
  -r, --repo URL      repository to download from
  -w, --work DIR      build folder (default: ~/wine-build); installs to /tmp/wine-install-wow64
  -o, --output FILE   also pack the installed build into FILE (.tar.xz)
  -t, --template FILE an old prefixPack.txz whose extras and settings go into the new one
  -j, --jobs N        parallel compile jobs (default: number of CPUs)
      --no-deps       don't install packages
      --deps-only     install packages and stop
  -h, --help          show this help
USAGE
}

die() { echo "error: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

PREFIX=/tmp/wine-install-wow64

REPO=https://github.com/rorother1-create/wine.git
BRANCH=Winlator
SOURCE=
WORK=$HOME/wine-build
OUTPUT=
TEMPLATE=
JOBS=$(nproc)
DEPS=1
DEPS_ONLY=0

while [ $# -gt 0 ]; do
    case $1 in
        -s|--source|-b|--branch|-r|--repo|-w|--work|-o|--output|-t|--template|-j|--jobs)
            [ $# -ge 2 ] || die "$1 needs a value" ;;
    esac
    case $1 in
        -s|--source) SOURCE=$2; shift 2 ;;
        -b|--branch) BRANCH=$2; shift 2 ;;
        -r|--repo)   REPO=$2; shift 2 ;;
        -w|--work)   WORK=$2; shift 2 ;;
        -o|--output) OUTPUT=$2; shift 2 ;;
        -t|--template) TEMPLATE=$2; shift 2 ;;
        -j|--jobs)   JOBS=$2; shift 2 ;;
        -j[0-9]*)    JOBS=${1#-j}; shift ;;
        --no-deps)   DEPS=0; shift ;;
        --deps-only) DEPS_ONLY=1; shift ;;
        -h|--help)   usage; exit 0 ;;
        --)          shift; break ;;
        *)           usage >&2; die "unknown option: $1" ;;
    esac
done

[ "$(uname -m)" = x86_64 ] || die "this script only builds on an x86_64 host"

install_deps() {
    command -v apt-get >/dev/null || die "apt-get not found (Ubuntu/Debian only)"
    local sudo=
    if [ "$(id -u)" -ne 0 ]; then sudo=sudo; fi

    local packages=(
        # from the wine-wow64 job of your workflow
        debootstrap perl git wget xz-utils bubblewrap autoconf flex bison
        gcc-multilib g++-multilib mingw-w64 gettext libgettextpo-dev locales language-pack-zh-hans
        libx11-dev libxext-dev libxi-dev libxrandr-dev libxcursor-dev libxcomposite-dev
        libxdamage-dev libxfixes-dev libxxf86vm-dev libxrender-dev libxinerama-dev
        libgl-dev libglu-dev libosmesa6-dev libsdl2-dev libfreetype6-dev libfontconfig1-dev
        libpcap-dev libdbus-1-dev libssl-dev libasound2-dev libpulse-dev libudev-dev
        libcups2-dev libjpeg-dev libpng-dev libtiff-dev libxml2-dev
        libvulkan-dev vulkan-tools libvulkan1 mesa-vulkan-drivers
        libunwind-dev libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev
        libgstreamer-plugins-good1.0-dev libgstreamer-plugins-bad1.0-dev 'gstreamer1.0-*'
        libmpg123-dev libopenal-dev libfaad-dev libflac-dev libvorbis-dev
        libx264-dev libx265-dev libvpx-dev libtheora-dev
    )

    step "Installing ${#packages[@]} packages"
    $sudo apt-get update
    $sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
}

# Generate prefixPack.txz with the Wine that was just installed; runs in a subshell
make_prefix() (
    work=$(mktemp -d "$WORK/prefix.XXXXXX")
    server=$PREFIX/bin/wineserver
    # a clean environment, with the Windows user name Winlator uses
    run_clean() {
        env -i PATH="$PATH" LANG=en_US.UTF-8 HOME="$work/home" USER=xuser WINEPREFIX="$work/home/.wine" \
            WINEDLLOVERRIDES="mscoree,mshtml=" WINEDEBUG=-all "$@"
    }
    trap 'run_clean "$server" -k >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

    # the Winlator build keeps its wineserver sockets here
    rootfs_tmp=/data/data/com.winlator/files/rootfs/tmp
    if [ ! -w "$rootfs_tmp" ]; then
        mkdir -p "$rootfs_tmp" 2>/dev/null || { sudo mkdir -p "$rootfs_tmp" && sudo chmod 1777 "$rootfs_tmp"; }
    fi

    mkdir "$work/home"
    run_clean "$PREFIX/bin/wine" wineboot -i
    run_clean "$server" -w
    [ -f "$work/home/.wine/drive_c/windows/system32/kernel32.dll" ] || die "wineboot did not create the prefix"

    if [ -n "$TEMPLATE" ]; then
        echo "Copying extras and settings from $(basename "$TEMPLATE")"
        mkdir "$work/template"
        tar -xf "$TEMPLATE" -C "$work/template" --no-same-owner
        [ -d "$work/template/.wine/drive_c" ] || die "the template has no .wine/drive_c"
        python3 - "$work/template/.wine" "$work/home/.wine" <<'PY'
import os, re, shutil, sys

old, new = sys.argv[1], sys.argv[2]

def signature(path):
    if os.path.islink(path) or not os.path.isfile(path):
        return b''
    with open(path, 'rb') as f:
        f.seek(0x40)
        return f.read(20)

def from_wine(path):
    return signature(path).startswith((b'Wine builtin DLL', b'Wine placeholder DLL'))

# 1. files: add what Wine did not create, never bring back the old Wine's own DLLs
added = replaced = 0
for root, dirs, files in os.walk(os.path.join(old, 'drive_c')):
    rel = os.path.relpath(root, old)
    if rel.lower().startswith('drive_c/windows/winsxs'):
        continue
    os.makedirs(os.path.join(new, rel), exist_ok=True)
    links = [d for d in dirs if os.path.islink(os.path.join(root, d))]
    for name in files + links:
        src, dst = os.path.join(root, name), os.path.join(new, rel, name)
        if from_wine(src):
            continue
        if not os.path.lexists(dst):
            shutil.copy2(src, dst, follow_symlinks=False)
            added += 1
        elif from_wine(dst) and open(src, 'rb').read(2) == b'MZ':
            os.remove(dst)  # a native DLL the template installed over a builtin one
            shutil.copy2(src, dst)
            replaced += 1

# 2. drive letters exactly as in the template
devices = os.path.join(old, 'dosdevices')
if os.path.isdir(devices):
    target = os.path.join(new, 'dosdevices')
    shutil.rmtree(target)
    shutil.copytree(devices, target, symlinks=True)

# 3. registry
def parse(path):
    head, keys, key, entry = [], {}, None, None
    for line in open(path, encoding='utf-8', errors='surrogateescape').read().split('\n'):
        if entry is not None:                      # continuation of a long value
            key[1][entry].append(line)
            if not line.endswith('\\'):
                entry = None
        elif line.startswith('['):
            name = line[:line.rindex(']') + 1].lower()
            key = keys.setdefault(name, [[line], {}])
        elif key is None:
            head.append(line)
        elif line.startswith(('"', '@')):
            m = re.match(r'(@|"(?:\\.|[^"\\])*")=', line)
            value = m.group(1).lower() if m else line
            key[1][value] = [line]
            if line.endswith('\\'):
                entry = value
        elif line:
            key[0].append(line)
    return head, keys

def write(path, head, keys):
    out = '\n'.join(head).rstrip('\n') + '\n'
    for meta, values in keys.values():
        out += '\n' + '\n'.join(meta + [l for v in values.values() for l in v]) + '\n'
    open(path, 'w', encoding='utf-8', errors='surrogateescape').write(out)

# system.reg holds this Wine's own registrations, so only these trees are taken over
SYSTEM_TREES = re.compile(r'^\[software\\\\(wow6432node\\\\)?(wine|mono|microsoft\\\\'
                          r'(\.netframework|windows\\\\currentversion\\\\uninstall|'
                          r'windows nt\\\\currentversion\\\\(fonts|fontsubstitutes)))[\\\]]')

for name in ('user.reg', 'userdef.reg', 'system.reg'):
    if not os.path.exists(os.path.join(old, name)):
        continue
    _, old_keys = parse(os.path.join(old, name))
    head, keys = parse(os.path.join(new, name))
    for key, (meta, values) in old_keys.items():
        if name == 'system.reg':
            if not SYSTEM_TREES.match(key):
                continue
            entry = keys.setdefault(key, [meta, {}])
            for value, lines in values.items():
                entry[1].setdefault(value, lines)  # keep the new Wine's value
        else:
            keys.setdefault(key, [meta, {}])[1].update(values)  # the template wins
    write(os.path.join(new, name), head, keys)

print(f'added {added} files, replaced {replaced} with native versions')
PY
    fi

    # the template ships without this, so Wine checks the prefix on the first start
    rm -f "$work/home/.wine/.update-timestamp"
    XZ_OPT=-T0 tar -C "$work/home" --owner=0 --group=0 -cJf "$PREFIX/prefixPack.txz" .wine
)

[ "$DEPS" = 0 ] || install_deps
[ "$DEPS_ONLY" = 0 ] || exit 0

CONFIGURE=(
    --enable-win64
    --enable-archs=i386,x86_64
    --prefix="$PREFIX"
    --with-x
    --with-vulkan
    --with-alsa
    --with-pulse
    --with-freetype
    --with-fontconfig
    --with-gstreamer
    --with-gettext
    --with-sdl
    --enable-nls
    --disable-winemenubuilder
    --disable-win16
    --disable-tests
    --without-ldap
    --without-capi
    --without-oss
    --without-cups
    --without-dbus
    --without-coreaudio
    --without-gphoto
    --without-osmesa
    --without-sane
    --without-pcap
    --without-pcsclite
    --without-udev
    --without-unwind
    --without-usb
    --without-v4l2
    --without-wayland
)

# compilers and flags, as in the wine-wow64 job
export CROSSCC="x86_64-w64-mingw32-gcc"
export CROSSCXX="x86_64-w64-mingw32-g++"
export CFLAGS="-march=x86-64 -msse3 -mfpmath=sse -O3 -ftree-vectorize -pipe"
export CXXFLAGS="$CFLAGS"
export CROSSCFLAGS="$CFLAGS"
export CROSSCXXFLAGS="$CFLAGS"

mkdir -p "$WORK"
WORK=$(readlink -f "$WORK")
if [ -n "$OUTPUT" ]; then OUTPUT=$(readlink -m "$OUTPUT"); fi
if [ -n "$TEMPLATE" ]; then
    [ -f "$TEMPLATE" ] || die "template not found: $TEMPLATE"
    TEMPLATE=$(readlink -f "$TEMPLATE")
fi

if [ -z "$SOURCE" ]; then
    SOURCE=$WORK/src
    step "Downloading branch $BRANCH from $REPO"
    [ -d "$SOURCE/.git" ] || git init -q "$SOURCE"
    git -C "$SOURCE" fetch --depth 1 "$REPO" "$BRANCH"
    git -C "$SOURCE" checkout -q --detach FETCH_HEAD
fi
SOURCE=$(readlink -f "$SOURCE")
[ -x "$SOURCE/configure" ] || die "no Wine source in $SOURCE"

mkdir -p "$WORK/build"
cd "$WORK/build"
if [ ! -f Makefile ]; then
    step "Configuring"
    "$SOURCE/configure" "${CONFIGURE[@]}" "$@"
fi

step "Compiling with $JOBS jobs"
make -j"$JOBS"

step "Installing into $PREFIX"
make -j"$JOBS" install

step "Making prefixPack.txz"
make_prefix

if [ -n "$OUTPUT" ]; then
    step "Packing $OUTPUT"
    mkdir -p "$(dirname "$OUTPUT")"
    XZ_OPT=-T0 tar -C "$PREFIX" -cJf "$OUTPUT" .
fi

step "Done: $("$PREFIX/bin/wine" --version)"
