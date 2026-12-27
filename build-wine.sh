#!/usr/bin/env bash
# Build the Winlator branch of Wine (32-bit + 64-bit, WoW64) on x86_64 Ubuntu 24.04.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: build-wine.sh [options] [-- extra configure arguments]

  -s, --source DIR    build an existing checkout instead of downloading one
  -b, --branch NAME   branch to download (default: Winlator)
  -r, --repo URL      repository to download from
  -w, --work DIR      build folder (default: ~/wine-build); installs to /tmp/wine-install-proton
  -o, --output FILE   also pack the installed build into FILE (.tar.xz)
  -j, --jobs N        parallel compile jobs (default: number of CPUs)
      --no-deps       don't install packages
      --deps-only     install packages and stop
  -h, --help          show this help
USAGE
}

die() { echo "error: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

PREFIX=/tmp/wine-install-proton

REPO=https://github.com/rorother1-create/wine.git
BRANCH=Winlator
SOURCE=
WORK=$HOME/wine-build
OUTPUT=
JOBS=$(nproc)
DEPS=1
DEPS_ONLY=0

while [ $# -gt 0 ]; do
    case $1 in
        -s|--source|-b|--branch|-r|--repo|-w|--work|-o|--output|-j|--jobs)
            [ $# -ge 2 ] || die "$1 needs a value" ;;
    esac
    case $1 in
        -s|--source) SOURCE=$2; shift 2 ;;
        -b|--branch) BRANCH=$2; shift 2 ;;
        -r|--repo)   REPO=$2; shift 2 ;;
        -w|--work)   WORK=$2; shift 2 ;;
        -o|--output) OUTPUT=$2; shift 2 ;;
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
        # for --with-gnutls, --with-capi, --with-krb5 and --with-opencl
        libgnutls28-dev libcapi20-dev libkrb5-dev ocl-icd-opencl-dev
        # also used by Winlator's Wine
        unixodbc-dev libv4l-dev
    )

    step "Installing ${#packages[@]} packages"
    $sudo apt-get update
    $sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
}

[ "$DEPS" = 0 ] || install_deps
[ "$DEPS_ONLY" = 0 ] || exit 0

CONFIGURE=(
    --enable-win64
    --enable-archs=i386,x86_64
    --prefix="$PREFIX"
    --with-x
    --x-includes=/usr/include
    --x-libraries=/usr/lib/x86_64-linux-gnu
    --with-freetype
    --with-fontconfig
    --enable-nls
    --disable-win16
    --disable-tests
    --with-xinput
    --with-xinput2
    --with-xshape
    --with-xshm
    --with-xcomposite
    --with-xcursor
    --without-xinerama
    --without-xrandr
    --with-xrender
    --with-xxf86vm
    --with-alsa
    --with-pulse
    --with-sdl
    --with-gstreamer
    --without-ldap
    --with-capi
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
    --with-v4l2
    --without-wayland
    --with-gnutls
    --with-krb5
    --with-opencl
    --without-ffmpeg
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
rm -rf "$PREFIX"
make -j"$JOBS" install
# Winlator's Wine ships none of these
rm -rf "$PREFIX/include" "$PREFIX/share/man" "$PREFIX/share/applications"
find "$PREFIX/lib" -name '*.a' -delete

if [ -n "$OUTPUT" ]; then
    step "Packing $OUTPUT"
    mkdir -p "$(dirname "$OUTPUT")"
    XZ_OPT=-T0 tar -C "$PREFIX" -cJf "$OUTPUT" .
fi

step "Done: $("$PREFIX/bin/wine" --version)"
