#!/usr/bin/env bash
# compilelinux.sh — Build the RNRC CLI and Qt GUI on Ubuntu 20.04 through 26.04.
#
# Detects the release from /etc/os-release, installs that release's packages,
# and compiles:
#   src/RNRCd
#   RNRC-qt
#
# OpenSSL stays on 1.x. Ubuntu 20.04 already ships OpenSSL 1.1. Ubuntu 22.04
# and later ship OpenSSL 3, which this tree rejects, so those releases build
# OpenSSL 1.1.1w into /usr/local/openssl-1.1.
#
#   BUILD_GUI=0 ./compilelinux.sh     # daemon only
#   JOBS=4 ./compilelinux.sh
#   OPENSSL_PREFIX=/opt/openssl-1.1 ./compilelinux.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

JOBS="${JOBS:-$(nproc 2>/dev/null || echo 2)}"
BUILD_GUI="${BUILD_GUI:-1}"
OPENSSL_VER="${OPENSSL_VER:-1.1.1w}"
OPENSSL_PREFIX="${OPENSSL_PREFIX:-/usr/local/openssl-1.1}"
DEPS_DIR="${DEPS_DIR:-$ROOT/depends}"

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

run_root() {
    if [[ "$(id -u)" -eq 0 ]]; then
        "$@"
    else
        command -v sudo >/dev/null 2>&1 || die "This step needs root. Re-run as root or install sudo."
        sudo "$@"
    fi
}

# Print the OpenSSL major version encoded in a header, or nothing.
openssl_major() {
    local hdr="$1"
    [[ -f "$hdr" ]] || return 0
    local num
    num="$(sed -n 's/^[[:space:]]*#[[:space:]]*define[[:space:]]\{1,\}OPENSSL_VERSION_NUMBER[[:space:]]\{1,\}\(0x[0-9A-Fa-f][0-9A-Fa-f]*\).*/\1/p' "$hdr" | head -n 1)"
    [[ -n "$num" ]] || return 0
    echo $(( (num >> 28) & 15 ))
}

detect_ubuntu() {
    [[ -f /etc/os-release ]] || die "Cannot detect the Linux release: /etc/os-release is missing."
    # shellcheck source=/dev/null
    . /etc/os-release

    local version=""
    if [[ "${ID:-}" == "ubuntu" ]]; then
        version="${VERSION_ID:-}"
    elif [[ "${ID_LIKE:-}" == *ubuntu* ]]; then
        if [[ "${VERSION_ID:-}" =~ ^2[0-6]\. ]]; then
            version="${VERSION_ID}"
        else
            case "${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}" in
                focal)    version="20.04" ;;
                jammy)    version="22.04" ;;
                noble)    version="24.04" ;;
                resolute) version="26.04" ;;
            esac
        fi
    fi

    [[ -n "$version" ]] || die "This script supports Ubuntu 20.04 through 26.04 (detected: ${PRETTY_NAME:-unknown})."

    local major="${version%%.*}"
    if (( major < 20 || major > 26 )); then
        die "Ubuntu ${version} is outside the supported range (20.04 through 26.04)."
    fi

    UBUNTU_VERSION="$version"
    UBUNTU_MAJOR="$major"
    log "Detected ${PRETTY_NAME:-Ubuntu $version} (treated as Ubuntu ${version})"
}

enable_universe() {
    if apt-cache show qtbase5-dev >/dev/null 2>&1; then
        return 0
    fi
    log "Enabling the universe archive (Qt 5 packages live there)"
    run_root apt-get update
    run_root apt-get install -y software-properties-common
    run_root add-apt-repository -y universe
    run_root apt-get update
}

install_packages() {
    log "Installing build packages"
    run_root apt-get update
    enable_universe

    local pkgs=(
        build-essential
        g++
        make
        pkg-config
        perl
        ca-certificates
        curl
        libboost-all-dev
        libminiupnpc-dev
        libqrencode-dev
    )
    if apt-cache show libdb++-dev >/dev/null 2>&1; then
        pkgs+=(libdb++-dev)
    elif apt-cache show libdb5.3++-dev >/dev/null 2>&1; then
        pkgs+=(libdb5.3++-dev)
    else
        die "Neither libdb++-dev nor libdb5.3++-dev is available."
    fi

    # System OpenSSL 1.x (Ubuntu 20.04). Later releases must not contribute
    # OpenSSL 3 headers ahead of the 1.1 tree built below.
    local sys_major
    sys_major="$(openssl_major /usr/include/openssl/opensslv.h || true)"
    if [[ "${sys_major:-}" == "1" ]]; then
        pkgs+=(libssl-dev)
    fi

    if [[ "$BUILD_GUI" == "1" ]]; then
        apt-cache show qtbase5-dev >/dev/null 2>&1 || die "qtbase5-dev is not available. Enable universe and retry."
        pkgs+=(qtbase5-dev qttools5-dev-tools)
    fi

    run_root env DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}"
}

need_private_openssl() {
    local prefix_major sys_major
    prefix_major="$(openssl_major "$OPENSSL_PREFIX/include/openssl/opensslv.h" || true)"
    if [[ "${prefix_major:-}" == "1" && -e "$OPENSSL_PREFIX/lib/libssl.so" ]]; then
        return 1
    fi
    sys_major="$(openssl_major /usr/include/openssl/opensslv.h || true)"
    if [[ "${sys_major:-}" == "1" ]]; then
        return 1
    fi
    return 0
}

build_openssl11() {
    if ! need_private_openssl; then
        if [[ -e "$OPENSSL_PREFIX/lib/libssl.so" ]]; then
            log "Using OpenSSL 1.x at $OPENSSL_PREFIX"
            USE_OPENSSL_PREFIX=1
        else
            log "Using the system OpenSSL 1.x"
            USE_OPENSSL_PREFIX=0
        fi
        return 0
    fi

    log "System OpenSSL is not 1.x. Building OpenSSL ${OPENSSL_VER}"
    local src_dir="$DEPS_DIR/src"
    local tarball="$src_dir/openssl-${OPENSSL_VER}.tar.gz"
    local unpacked="$src_dir/openssl-${OPENSSL_VER}"
    mkdir -p "$src_dir"

    if [[ ! -f "$tarball" ]]; then
        curl -fL --retry 3 -o "$tarball" \
            "https://www.openssl.org/source/old/1.1.1/openssl-${OPENSSL_VER}.tar.gz" \
            || curl -fL --retry 3 -o "$tarball" \
                "https://github.com/openssl/openssl/releases/download/OpenSSL_${OPENSSL_VER//./_}/openssl-${OPENSSL_VER}.tar.gz"
    fi

    rm -rf "$unpacked"
    tar -xzf "$tarball" -C "$src_dir"

    local gcc_major extra=()
    gcc_major="$("${CC:-gcc}" -dumpversion | cut -d. -f1)"
    # GCC 14+ treats old C as an error, and GCC 15 defaults to C23.
    # OpenSSL 1.1.1 is C. Pin the language so 1.1.1w still builds.
    if (( gcc_major >= 14 )); then
        extra+=(-std=gnu17 -Wno-error=implicit-function-declaration -Wno-error=int-conversion -Wno-error=incompatible-pointer-types)
    fi

    (
        cd "$unpacked"
        ./config --prefix="$OPENSSL_PREFIX" --openssldir="$OPENSSL_PREFIX" \
            shared -fPIC "${extra[@]}"
        make -j"$JOBS" build_libs build_programs
    )
    run_root make -C "$unpacked" install_sw
    USE_OPENSSL_PREFIX=1
}

openssl_make_args() {
    if [[ "${USE_OPENSSL_PREFIX:-0}" == "1" ]]; then
        printf '%s\n' \
            "OPENSSL_INCLUDE_PATH=${OPENSSL_PREFIX}/include" \
            "OPENSSL_LIB_PATH=${OPENSSL_PREFIX}/lib"
    fi
}

assert_openssl1_link() {
    local bin="$1"
    local needed
    needed="$(readelf -d "$bin" | awk '/NEEDED/ && /libssl/ {print}')"
    [[ -n "$needed" ]] || die "$bin does not link libssl."
    if [[ "$needed" == *libssl.so.3* ]]; then
        die "$bin linked OpenSSL 3 ($needed). OpenSSL 1.x is required."
    fi
    if [[ "$needed" != *libssl.so.1* ]]; then
        die "$bin linked an unexpected libssl: $needed"
    fi
    log "$bin links ${needed}"
}

build_cli() {
    log "Building CLI (src/RNRCd) with ${CXX:-g++}"
    local -a args=()
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && args+=("$line")
    done < <(openssl_make_args)

    make -C "$ROOT/src" -f makefile.unix -j"$JOBS" \
        CC="${CC:-gcc}" CXX="${CXX:-g++}" \
        "${args[@]}"
    [[ -x "$ROOT/src/RNRCd" ]] || die "src/RNRCd was not produced."
    assert_openssl1_link "$ROOT/src/RNRCd"
}

find_qmake() {
    if [[ -n "${QMAKE:-}" ]]; then
        command -v "$QMAKE" >/dev/null 2>&1 || die "QMAKE=$QMAKE was not found."
        echo "$QMAKE"
        return
    fi
    if [[ -x /usr/lib/qt5/bin/qmake ]]; then
        echo /usr/lib/qt5/bin/qmake
        return
    fi
    if command -v qmake >/dev/null 2>&1; then
        echo qmake
        return
    fi
    die "qmake was not found. Install qtbase5-dev."
}

build_gui() {
    [[ "$BUILD_GUI" == "1" ]] || return 0
    local qmake
    qmake="$(find_qmake)"
    log "Building Qt GUI (RNRC-qt) with $qmake and ${CXX:-g++}"

    local -a args=()
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && args+=("$line")
    done < <(openssl_make_args)

    (
        cd "$ROOT"
        "$qmake" \
            QMAKE_CC="${CC:-gcc}" \
            QMAKE_CXX="${CXX:-g++}" \
            QMAKE_LINK="${CXX:-g++}" \
            "${args[@]}" \
            RNRC-qt.pro
        make -j"$JOBS"
    )
    [[ -x "$ROOT/RNRC-qt" ]] || die "RNRC-qt was not produced."
    assert_openssl1_link "$ROOT/RNRC-qt"
}

detect_ubuntu
export CC="${CC:-gcc}"
export CXX="${CXX:-g++}"
command -v "$CXX" >/dev/null 2>&1 || die "Compiler $CXX was not found."
log "Compiler: $("$CXX" --version | head -n 1)"

install_packages
build_openssl11
build_cli
build_gui

log "Done."
log "CLI: $ROOT/src/RNRCd"
if [[ "$BUILD_GUI" == "1" ]]; then
    log "GUI: $ROOT/RNRC-qt"
fi
