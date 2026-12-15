#!/usr/bin/env bash
# Build the RNRC macOS CLI and GUI on a local Mac.
# Requires macOS. Installs Xcode Command Line Tools and Homebrew when they
# are missing, then installs or builds the libraries this tree needs.
# OpenSSL stays on 1.x. Homebrew's openssl formula is OpenSSL 3 and is not used.
#
# Produces:
#   release/macos/RNRCd
#   release/macos/RNRC-Qt.app
#
# Usage:
#   ./compile-macos.sh
#   BUILD_CLI=0 ./compile-macos.sh
#   BUILD_GUI=0 ./compile-macos.sh
#   USE_UPNP=1 ./compile-macos.sh
#   MACOSX_DEPLOYMENT_TARGET=12.0 ./compile-macos.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"

JOBS="${JOBS:-$(sysctl -n hw.logicalcpu 2>/dev/null || echo 2)}"
RELEASE_DIR="$ROOT/release/macos"
DEPS_DIR="${DEPS_DIR:-$ROOT/depends/macos}"
LOG_DIR="${LOG_DIR:-$RELEASE_DIR/logs}"
BUILD_STAMP="${BUILD_STAMP:-$(date +%Y%m%d-%H%M%S)}"
LOG_FILE="${LOG_FILE:-$LOG_DIR/compile-macos-${BUILD_STAMP}.log}"
ERRORS_FILE="${ERRORS_FILE:-$LOG_DIR/compile-macos-${BUILD_STAMP}.errors.txt}"
BUILD_GUI="${BUILD_GUI:-1}"
BUILD_CLI="${BUILD_CLI:-1}"
USE_UPNP="${USE_UPNP:--}"
USE_QRCODE="${USE_QRCODE:-0}"
DEPLOY_APP="${DEPLOY_APP:-1}"
OPENSSL_VER="${OPENSSL_VER:-1.1.1w}"

if [[ -z "${MACOSX_DEPLOYMENT_TARGET:-}" ]]; then
    if [[ "$(uname -m 2>/dev/null || echo unknown)" == "arm64" ]]; then
        MACOSX_DEPLOYMENT_TARGET="11.0"
    else
        MACOSX_DEPLOYMENT_TARGET="10.15"
    fi
fi
export MACOSX_DEPLOYMENT_TARGET

ts() { date '+%Y-%m-%d %H:%M:%S'; }
log() { printf '\n[%s] ==> %s\n' "$(ts)" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(ts)" "$*" >&2; }
die() {
    printf '[%s] ERROR: %s\n' "$(ts)" "$*" >&2
    if [[ -n "${LOG_FILE:-}" ]]; then
        printf '[%s] ERROR: %s\n' "$(ts)" "$*" >> "$LOG_FILE" 2>/dev/null || true
        printf '[%s] Full build log: %s\n' "$(ts)" "$LOG_FILE" >&2
        printf '[%s] Error extract: %s\n' "$(ts)" "${ERRORS_FILE:-}" >&2
    fi
    exit 1
}

need_cmd() { command -v "$1" >/dev/null 2>&1; }

verify_file() {
    local file="$1" message="${2:-missing file: $1}"
    [[ -e "$file" ]] || die "$message"
}

run_root() {
    if [[ "$(id -u)" -eq 0 ]]; then
        "$@"
    else
        need_cmd sudo || die "This step needs an administrator. Re-run as root or install sudo."
        sudo "$@"
    fi
}

write_error_extract() {
    local source="${1:-$LOG_FILE}"
    local destination="${2:-$ERRORS_FILE}"
    [[ -f "$source" ]] || return 0
    mkdir -p "$(dirname "$destination")"
    {
        echo "=== RNRC macOS build error extract ==="
        echo "Generated: $(date -Is 2>/dev/null || date)"
        echo "Source log: $source"
        echo
        echo "--- matching lines ---"
        grep -nE \
            'error:|undefined reference|ld:|fatal error:|cannot find -l|^\[.*\] ERROR:|make(\[[0-9]+\])?: \*\*\*' \
            "$source" 2>/dev/null | tail -n 200 || echo "(no matching error lines found)"
        echo
        echo "--- last 80 lines ---"
        tail -n 80 "$source" 2>/dev/null || true
    } > "$destination"
}

setup_logging() {
    mkdir -p "$LOG_DIR" "$RELEASE_DIR"
    : > "$LOG_FILE"
    ln -sfn "$(basename "$LOG_FILE")" "$LOG_DIR/compile-macos-latest.log"
    ln -sfn "$(basename "$ERRORS_FILE")" "$LOG_DIR/compile-macos-latest.errors.txt"
    {
        echo "================================================================"
        echo " RNRC compile-macos.sh"
        echo " Started:     $(date -Is 2>/dev/null || date)"
        echo " Log file:    $LOG_FILE"
        echo " Errors file: $ERRORS_FILE"
        echo " ROOT:        $ROOT"
        echo " JOBS:        $JOBS"
        echo " BUILD_CLI:   $BUILD_CLI"
        echo " BUILD_GUI:   $BUILD_GUI"
        echo " USE_UPNP:    $USE_UPNP"
        echo " DEPLOY_APP:  $DEPLOY_APP"
        echo " Deploy tgt:  $MACOSX_DEPLOYMENT_TARGET"
        echo " Host:        $(uname -a 2>/dev/null || true)"
        echo " Arch:        $(uname -m 2>/dev/null || true)"
        echo "================================================================"
        echo
    } | tee -a "$LOG_FILE"
}

openssl_major() {
    local hdr="$1"
    [[ -f "$hdr" ]] || return 0
    local num
    num="$(sed -n 's/^[[:space:]]*#[[:space:]]*define[[:space:]]\{1,\}OPENSSL_VERSION_NUMBER[[:space:]]\{1,\}\(0x[0-9A-Fa-f][0-9A-Fa-f]*\).*/\1/p' "$hdr" | head -n 1)"
    [[ -n "$num" ]] || return 0
    echo $(( (num >> 28) & 15 ))
}

openssl_prefix_ok() {
    local prefix="$1"
    local major
    major="$(openssl_major "$prefix/include/openssl/opensslv.h" || true)"
    [[ "${major:-}" == "1" && -e "$prefix/lib/libssl.dylib" ]]
}

check_macos() {
    [[ "$(uname -s)" == "Darwin" ]] ||
        die "This script must run on macOS."
    log "macOS $(sw_vers -productVersion 2>/dev/null || echo '?') ($(uname -m))"
}

ensure_command_line_tools() {
    if xcode-select -p >/dev/null 2>&1; then
        log "Xcode Command Line Tools: $(xcode-select -p)"
        return 0
    fi
    log "Installing Xcode Command Line Tools"
    local label
    label="$(softwareupdate -l 2>/dev/null | sed -n 's/^.*Label: \(Command Line Tools for Xcode.*\)/\1/p' | head -n 1 || true)"
    if [[ -n "$label" ]]; then
        run_root softwareupdate -i "$label" --verbose || true
    fi
    if ! xcode-select -p >/dev/null 2>&1; then
        xcode-select --install >/dev/null 2>&1 || true
        die "Xcode Command Line Tools are not installed. Approve the installer dialog, then rerun ./compile-macos.sh"
    fi
}

find_brew() {
    if [[ -n "${HOMEBREW_PREFIX:-}" && -x "${HOMEBREW_PREFIX}/bin/brew" ]]; then
        echo "${HOMEBREW_PREFIX}/bin/brew"
    elif [[ -x /opt/homebrew/bin/brew ]]; then
        echo /opt/homebrew/bin/brew
    elif [[ -x /usr/local/bin/brew ]]; then
        echo /usr/local/bin/brew
    elif need_cmd brew; then
        command -v brew
    else
        return 1
    fi
}

ensure_homebrew() {
    if ! BREW="$(find_brew)"; then
        log "Homebrew is missing. Installing it"
        NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
        BREW="$(find_brew)" || die "Homebrew installation finished but brew was not found."
    fi
    export HOMEBREW_PREFIX="$("$BREW" --prefix)"
    if [[ -x "$HOMEBREW_PREFIX/bin/brew" ]]; then
        # shellcheck disable=SC2046
        eval "$("$BREW" shellenv)"
    fi
    export PATH="$HOMEBREW_PREFIX/bin:$PATH"
    log "Homebrew: $BREW (prefix=$HOMEBREW_PREFIX)"
}

brew_pkg_installed() {
    "$BREW" list --versions "$1" >/dev/null 2>&1
}

install_brew_pkg() {
    local package="$1"
    if brew_pkg_installed "$package"; then
        log "Homebrew package present: $package"
        return 0
    fi
    log "Installing Homebrew package: $package"
    "$BREW" install "$package"
}

install_brew_deps() {
    install_brew_pkg boost
    install_brew_pkg pkg-config
    if [[ "$BUILD_GUI" == "1" ]]; then
        if ! install_brew_pkg qt@5; then
            die "Qt 5 (qt@5) is not available from Homebrew. This wallet does not build with Qt 6."
        fi
    fi
    [[ "$USE_UPNP" == "-" ]] || install_brew_pkg miniupnpc
    [[ "$USE_QRCODE" == "1" ]] || true
    if [[ "$USE_QRCODE" == "1" ]]; then
        install_brew_pkg qrencode
    fi
}

brew_prefix() {
    "$BREW" --prefix "$1" 2>/dev/null
}

detect_boost_suffix() {
    local libdir="$1"
    if compgen -G "$libdir/libboost_system-mt.*" >/dev/null; then
        echo "-mt"
    elif compgen -G "$libdir/libboost_system.*" >/dev/null; then
        echo ""
    else
        die "Could not find libboost_system in $libdir"
    fi
}

detect_bdb_suffix() {
    local libdir="$1"
    if compgen -G "$libdir/libdb_cxx-4.8.*" >/dev/null; then
        echo "-4.8"
    elif compgen -G "$libdir/libdb_cxx.*" >/dev/null; then
        echo ""
    else
        die "Could not find libdb_cxx in $libdir"
    fi
}

detect_bdb_include() {
    local prefix="$1"
    if [[ -f "$prefix/include/db_cxx.h" ]]; then
        echo "$prefix/include"
    elif [[ -d "$prefix/include/db48" ]]; then
        echo "$prefix/include/db48"
    elif [[ -d "$prefix/include/db5" ]]; then
        echo "$prefix/include/db5"
    else
        die "Berkeley DB headers not found under $prefix/include"
    fi
}

build_bdb_source() {
    local prefix="$DEPS_DIR/db"
    if [[ -f "$prefix/include/db_cxx.h" ]] && { [[ -e "$prefix/lib/libdb_cxx.dylib" ]] || [[ -e "$prefix/lib/libdb_cxx-4.8.dylib" ]]; }; then
        log "Using Berkeley DB already built at $prefix"
        BDB_PREFIX="$prefix"
        return 0
    fi
    log "Homebrew has no Berkeley DB formula. Building it from source"
    local src="$DEPS_DIR/src"
    mkdir -p "$src"
    local tarball="" url unpacked=""
    local candidate
    for candidate in \
        "db-5.3.28.tar.gz|https://download.oracle.com/berkeley-db/db-5.3.28.tar.gz|db-5.3.28" \
        "db-4.8.30.NC.tar.gz|https://download.oracle.com/berkeley-db/db-4.8.30.NC.tar.gz|db-4.8.30.NC"
    do
        local name="${candidate%%|*}"
        local rest="${candidate#*|}"
        local this_url="${rest%%|*}"
        local dir="${rest#*|}"
        if curl -fL --retry 3 -o "$src/$name" "$this_url"; then
            tarball="$src/$name"
            url="$this_url"
            unpacked="$src/$dir"
            break
        fi
        rm -f "$src/$name"
    done
    [[ -n "$tarball" ]] || die "Could not download Berkeley DB."
    log "Downloaded Berkeley DB from $url"
    rm -rf "$unpacked"
    tar -xzf "$tarball" -C "$src"
    mkdir -p "$unpacked/build_unix"
    (
        cd "$unpacked/build_unix"
        ../dist/configure --enable-cxx --prefix="$prefix"
        make -j"$JOBS"
        make install
    )
    BDB_PREFIX="$prefix"
}

ensure_bdb() {
    local prefix=""
    if prefix="$(brew_prefix berkeley-db@4 2>/dev/null)" && [[ -d "$prefix" ]]; then
        log "Berkeley DB present: $prefix"
        BDB_PREFIX="$prefix"
        return 0
    fi
    if install_brew_pkg berkeley-db@4; then
        BDB_PREFIX="$(brew_prefix berkeley-db@4)"
        return 0
    fi
    warn "berkeley-db@4 is not installable from Homebrew"
    if prefix="$(brew_prefix berkeley-db 2>/dev/null)" && [[ -d "$prefix" ]]; then
        BDB_PREFIX="$prefix"
        return 0
    fi
    if install_brew_pkg berkeley-db; then
        BDB_PREFIX="$(brew_prefix berkeley-db)"
        return 0
    fi
    build_bdb_source
}

build_openssl11() {
    local prefix
    for prefix in "${OPENSSL_PREFIX:-}" "$DEPS_DIR/openssl-1.1" "/usr/local/openssl-1.1"; do
        [[ -n "$prefix" ]] || continue
        if openssl_prefix_ok "$prefix"; then
            log "Using OpenSSL 1.x at $prefix"
            OPENSSL_PREFIX="$prefix"
            return 0
        fi
    done

    prefix="$DEPS_DIR/openssl-1.1"
    log "Building OpenSSL ${OPENSSL_VER} (OpenSSL 3 is not used)"
    local src="$DEPS_DIR/src"
    local tarball="$src/openssl-${OPENSSL_VER}.tar.gz"
    local unpacked="$src/openssl-${OPENSSL_VER}"
    mkdir -p "$src"
    if [[ ! -f "$tarball" ]]; then
        curl -fL --retry 3 -o "$tarball" \
            "https://www.openssl.org/source/old/1.1.1/openssl-${OPENSSL_VER}.tar.gz" \
            || curl -fL --retry 3 -o "$tarball" \
                "https://github.com/openssl/openssl/releases/download/OpenSSL_${OPENSSL_VER//./_}/openssl-${OPENSSL_VER}.tar.gz"
    fi
    rm -rf "$unpacked"
    tar -xzf "$tarball" -C "$src"
    local target
    case "$(uname -m)" in
        arm64) target="darwin64-arm64-cc" ;;
        x86_64) target="darwin64-x86_64-cc" ;;
        *) die "Unsupported Mac architecture: $(uname -m)" ;;
    esac
    (
        cd "$unpacked"
        ./Configure "$target" --prefix="$prefix" --openssldir="$prefix" shared -fPIC -std=gnu17
        make -j"$JOBS" build_libs
        make install_sw
    )
    openssl_prefix_ok "$prefix" || die "OpenSSL 1.x was not installed at $prefix"
    OPENSSL_PREFIX="$prefix"
}

resolve_paths() {
    BOOST_PREFIX="$(brew_prefix boost)" || die "boost prefix missing"
    ensure_bdb
    build_openssl11

    OPENSSL_INCLUDE="$OPENSSL_PREFIX/include"
    OPENSSL_LIB="$OPENSSL_PREFIX/lib"
    BOOST_INCLUDE="$BOOST_PREFIX/include"
    BOOST_LIB="$BOOST_PREFIX/lib"
    BDB_INCLUDE="$(detect_bdb_include "$BDB_PREFIX")"
    BDB_LIB="$BDB_PREFIX/lib"
    BOOST_LIB_SUFFIX="$(detect_boost_suffix "$BOOST_LIB")"
    BDB_LIB_SUFFIX="$(detect_bdb_suffix "$BDB_LIB")"

    verify_file "$OPENSSL_INCLUDE/openssl/ssl.h" "OpenSSL 1.x headers missing"
    local major
    major="$(openssl_major "$OPENSSL_INCLUDE/openssl/opensslv.h")"
    [[ "$major" == "1" ]] || die "OpenSSL at $OPENSSL_PREFIX is not 1.x"
    verify_file "$BOOST_INCLUDE/boost/version.hpp" "Boost headers missing"
    verify_file "$BDB_INCLUDE/db_cxx.h" "Berkeley DB C++ header missing"

    log "OpenSSL 1.x: $OPENSSL_PREFIX"
    log "Boost: $BOOST_PREFIX (suffix=${BOOST_LIB_SUFFIX:-none})"
    log "Berkeley DB: $BDB_PREFIX (suffix=${BDB_LIB_SUFFIX:-none})"

    if [[ "$BUILD_GUI" == "1" ]]; then
        QT_PREFIX="$(brew_prefix qt@5)" || die "qt@5 prefix missing"
        export PATH="$QT_PREFIX/bin:$PATH"
        [[ -x "$QT_PREFIX/bin/qmake" ]] || die "qmake not found in $QT_PREFIX/bin"
        local qt_version
        qt_version="$("$QT_PREFIX/bin/qmake" -query QT_VERSION)"
        [[ "$qt_version" == 5.* ]] || die "qmake is Qt $qt_version. This wallet needs Qt 5."
        log "Qt: $QT_PREFIX ($qt_version)"
    fi
}

assert_openssl1_link() {
    local bin="$1"
    local linked
    linked="$(otool -L "$bin" | awk '/libssl/ {print $1}')"
    [[ -n "$linked" ]] || die "$bin does not link libssl."
    if [[ "$linked" == *libssl.3* || "$linked" == *libssl.3.* ]]; then
        die "$bin linked OpenSSL 3 ($linked). OpenSSL 1.x is required."
    fi
    log "$bin links $linked"
}

build_cli() {
    [[ "$BUILD_CLI" == "1" ]] || { log "Skipping CLI"; return 0; }

    log "Building RNRCd"
    local stage_log="$LOG_DIR/cli-${BUILD_STAMP}.log"
    ln -sfn "$(basename "$stage_log")" "$LOG_DIR/cli-latest.log"

    local mini_include="" mini_lib=""
    if [[ "$USE_UPNP" != "-" ]]; then
        local mini_prefix
        mini_prefix="$(brew_prefix miniupnpc)" || die "miniupnpc missing"
        mini_include="$mini_prefix/include"
        mini_lib="$mini_prefix/lib"
    fi

    set +e
    (
        cd "$ROOT/src"
        make -f makefile.osx clean || true
        make -C leveldb clean || true
        make -f makefile.osx -j"$JOBS" \
            CC=clang \
            CXX=clang++ \
            RELEASE=1 \
            USE_UPNP="$USE_UPNP" \
            MACOSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" \
            OPENSSL_INCLUDE_PATH="$OPENSSL_INCLUDE" \
            OPENSSL_LIB_PATH="$OPENSSL_LIB" \
            BOOST_INCLUDE_PATH="$BOOST_INCLUDE" \
            BOOST_LIB_PATH="$BOOST_LIB" \
            BOOST_LIB_SUFFIX="$BOOST_LIB_SUFFIX" \
            BDB_INCLUDE_PATH="$BDB_INCLUDE" \
            BDB_LIB_PATH="$BDB_LIB" \
            BDB_LIB_SUFFIX="$BDB_LIB_SUFFIX" \
            MINIUPNPC_INCLUDE_PATH="$mini_include" \
            MINIUPNPC_LIB_PATH="$mini_lib"
    ) 2>&1 | tee "$stage_log"
    local result=${PIPESTATUS[0]}
    set -e
    if [[ "$result" -ne 0 ]]; then
        write_error_extract "$stage_log" "$ERRORS_FILE"
        die "macOS CLI build failed; see $stage_log"
    fi

    verify_file "$ROOT/src/RNRCd" "RNRCd was not produced"
    cp -f "$ROOT/src/RNRCd" "$RELEASE_DIR/RNRCd"
    chmod +x "$RELEASE_DIR/RNRCd"
    strip "$RELEASE_DIR/RNRCd" 2>/dev/null || true
    assert_openssl1_link "$RELEASE_DIR/RNRCd"
    log "CLI artifact: $RELEASE_DIR/RNRCd"
}

build_gui() {
    [[ "$BUILD_GUI" == "1" ]] || { log "Skipping GUI"; return 0; }

    log "Building RNRC-Qt.app"
    local build_dir="$ROOT/build-macos-qt"
    rm -rf "$build_dir"
    mkdir -p "$build_dir"

    make -C "$ROOT/src/leveldb" clean >/dev/null 2>&1 || true

    local lrelease="$QT_PREFIX/bin/lrelease"
    [[ -x "$lrelease" ]] || die "lrelease missing from qt@5"
    local qmake="$QT_PREFIX/bin/qmake"

    local qmake_args=(
        "RELEASE=1"
        "USE_UPNP=${USE_UPNP}"
        "USE_QRCODE=${USE_QRCODE}"
        "USE_DBUS=0"
        "BOOST_INCLUDE_PATH=${BOOST_INCLUDE}"
        "BOOST_LIB_PATH=${BOOST_LIB}"
        "BOOST_LIB_SUFFIX=${BOOST_LIB_SUFFIX}"
        "BOOST_THREAD_LIB_SUFFIX=${BOOST_LIB_SUFFIX}"
        "BDB_INCLUDE_PATH=${BDB_INCLUDE}"
        "BDB_LIB_PATH=${BDB_LIB}"
        "BDB_LIB_SUFFIX=${BDB_LIB_SUFFIX}"
        "OPENSSL_INCLUDE_PATH=${OPENSSL_INCLUDE}"
        "OPENSSL_LIB_PATH=${OPENSSL_LIB}"
        "QMAKE_CC=clang"
        "QMAKE_CXX=clang++"
        "QMAKE_LINK=clang++"
        "QMAKE_MACOSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET}"
        "QMAKE_CXXFLAGS+=-mmacosx-version-min=${MACOSX_DEPLOYMENT_TARGET}"
        "QMAKE_LFLAGS+=-mmacosx-version-min=${MACOSX_DEPLOYMENT_TARGET}"
        "QMAKE_LRELEASE=${lrelease}"
    )

    if [[ "$USE_UPNP" != "-" ]]; then
        local mini_prefix
        mini_prefix="$(brew_prefix miniupnpc)" || die "miniupnpc missing"
        qmake_args+=(
            "MINIUPNPC_INCLUDE_PATH=${mini_prefix}/include"
            "MINIUPNPC_LIB_PATH=${mini_prefix}/lib"
        )
    fi
    if [[ "$USE_QRCODE" == "1" ]]; then
        local qr_prefix
        qr_prefix="$(brew_prefix qrencode)" || die "qrencode missing"
        qmake_args+=(
            "QRENCODE_INCLUDE_PATH=${qr_prefix}/include"
            "QRENCODE_LIB_PATH=${qr_prefix}/lib"
        )
    fi

    (
        cd "$build_dir"
        "$qmake" "${qmake_args[@]}" "$ROOT/RNRC-qt.pro"
    )

    local stage_log="$LOG_DIR/gui-${BUILD_STAMP}.log"
    ln -sfn "$(basename "$stage_log")" "$LOG_DIR/gui-latest.log"
    set +e
    make -C "$build_dir" -j"$JOBS" 2>&1 | tee "$stage_log"
    local result=${PIPESTATUS[0]}
    set -e
    if [[ "$result" -ne 0 ]]; then
        write_error_extract "$stage_log" "$ERRORS_FILE"
        die "macOS GUI build failed; see $stage_log"
    fi

    local app=""
    app="$(find "$build_dir" "$ROOT" -maxdepth 3 -name 'RNRC-Qt.app' -type d 2>/dev/null | head -n 1 || true)"
    [[ -n "$app" ]] ||
        app="$(find "$build_dir" "$ROOT" -maxdepth 3 -name 'RNRC-qt.app' -type d 2>/dev/null | head -n 1 || true)"
    [[ -n "$app" ]] || die "RNRC-Qt.app was not produced"

    rm -rf "$RELEASE_DIR/RNRC-Qt.app"
    cp -R "$app" "$RELEASE_DIR/RNRC-Qt.app"

    if [[ "$DEPLOY_APP" == "1" ]]; then
        local macdeploy="$QT_PREFIX/bin/macdeployqt"
        if [[ -x "$macdeploy" ]]; then
            log "Bundling Qt frameworks with macdeployqt"
            "$macdeploy" "$RELEASE_DIR/RNRC-Qt.app" -always-overwrite ||
                warn "macdeployqt failed; the app was left without bundled frameworks"
        else
            warn "macdeployqt not found; the target Mac may need Qt frameworks installed"
        fi
    fi

    local gui_bin="$RELEASE_DIR/RNRC-Qt.app/Contents/MacOS/RNRC-Qt"
    [[ -x "$gui_bin" ]] || gui_bin="$(find "$RELEASE_DIR/RNRC-Qt.app/Contents/MacOS" -type f -perm +111 | head -n 1)"
    [[ -n "$gui_bin" ]] || die "GUI executable missing inside RNRC-Qt.app"
    assert_openssl1_link "$gui_bin"
    log "GUI artifact: $RELEASE_DIR/RNRC-Qt.app"
}

main() {
    check_macos
    ensure_command_line_tools
    ensure_homebrew
    install_brew_deps
    resolve_paths
    mkdir -p "$RELEASE_DIR" "$LOG_DIR"
    build_cli
    build_gui
    [[ "$BUILD_CLI" != "1" ]] || verify_file "$RELEASE_DIR/RNRCd" "RNRCd artifact missing"
    [[ "$BUILD_GUI" != "1" ]] || verify_file "$RELEASE_DIR/RNRC-Qt.app" "RNRC-Qt.app artifact missing"
    log "macOS build completed successfully"
    log "Artifacts: $RELEASE_DIR"
}

run_with_log() {
    setup_logging
    local status_file
    status_file="$(mktemp)"
    set +e
    (
        set -euo pipefail
        main "$@"
        echo 0 > "$status_file"
    ) 2>&1 | tee -a "$LOG_FILE"
    local tee_result=${PIPESTATUS[0]}
    set -e
    local main_result=1
    [[ ! -f "$status_file" ]] || main_result="$(cat "$status_file" 2>/dev/null || echo 1)"
    rm -f "$status_file"
    if [[ "$main_result" != "0" || "$tee_result" -ne 0 ]]; then
        write_error_extract "$LOG_FILE" "$ERRORS_FILE"
        exit 1
    fi
}

run_with_log "$@"
