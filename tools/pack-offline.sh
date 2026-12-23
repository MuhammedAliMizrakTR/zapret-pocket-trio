#!/bin/sh
# ---------------------------------------------------------------------------
# Build an OFFLINE release zip: the module tree plus the Android binaries, so
# the installer never has to download anything.
#
#   tools/pack-offline.sh --binaries <dir|zip> [--out FILE] [--abis a,b] [--strict]
#
# <dir|zip> is anything that contains the binaries in this project's layout:
#   zapret/nfqws-aarch64  zapret/nfqws2-aarch64  dnscrypt/dnscrypt-proxy-arm64
#   curl-aarch64  system/app/VpnHotspot.apk
# i.e. the output of the CI build, or the `zapret-pocket.zip` of an upstream
# release. Final names (nfqws, nfqws2, dnscrypt-proxy, curl) are accepted too
# and are mapped back to the ABI names this module's installer expects.
#
# The tree is copied to a temporary directory first, so the repository is never
# touched and config/ (which does not exist in Git) can never leak into a build.
# ---------------------------------------------------------------------------
set -u

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
REPO_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
MODULE_DIR="$REPO_DIR/module"

BIN_SRC=""
OUT=""
ABIS="aarch64,arm,x86,x86_64"
STRICT=0

usage() {
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-1}"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --binaries) BIN_SRC="${2:-}"; shift 2 ;;
        --out)      OUT="${2:-}"; shift 2 ;;
        --abis)     ABIS="${2:-}"; shift 2 ;;
        --strict)   STRICT=1; shift ;;
        -h|--help)  usage 0 ;;
        *)          echo "! unknown argument: $1" >&2; usage 1 ;;
    esac
done

[ -n "$BIN_SRC" ] || { echo "! --binaries is required" >&2; usage 1; }
[ -e "$BIN_SRC" ] || { echo "! not found: $BIN_SRC" >&2; exit 1; }
[ -f "$MODULE_DIR/module.prop" ] || { echo "! no module tree at $MODULE_DIR" >&2; exit 1; }

TMP=$(mktemp -d 2>/dev/null || mktemp -d -t pack)
trap 'rm -rf "$TMP"' EXIT INT TERM

# --- 1) source -------------------------------------------------------------
SRC_ROOT="$BIN_SRC"
if [ -d "$BIN_SRC" ]; then
    :
elif [ -f "$BIN_SRC" ]; then
    mkdir -p "$TMP/src"
    if command -v unzip >/dev/null 2>&1; then
        unzip -q -o "$BIN_SRC" -d "$TMP/src" || { echo "! could not unpack $BIN_SRC" >&2; exit 1; }
    else
        echo "! unzip is required to read a zip source" >&2
        exit 1
    fi
    SRC_ROOT="$TMP/src"
    # a release archive may keep the module under module/
    [ -d "$SRC_ROOT/module/zapret" ] && SRC_ROOT="$SRC_ROOT/module"
else
    echo "! not a directory or file: $BIN_SRC" >&2
    exit 1
fi

# --- 2) staging tree -------------------------------------------------------
STAGE="$TMP/module"
cp -a "$MODULE_DIR" "$STAGE" || { echo "! could not copy the module tree" >&2; exit 1; }
rm -rf "$STAGE/.service" "$STAGE/config" "$STAGE/update" "$STAGE/disable" 2>/dev/null || true

# --- 3) binaries -----------------------------------------------------------
abi_suffix() {
    case "$1" in
        aarch64) echo "aarch64" ;;
        arm)     echo "arm" ;;
        x86)     echo "x86" ;;
        x86_64)  echo "x86_x64" ;;
        *)       return 1 ;;
    esac
}

# grab <dest> <label> <candidate>...
grab() {
    _g_dst="$1"; _g_label="$2"; shift 2
    for _g_rel in "$@"; do
        if [ -f "$SRC_ROOT/$_g_rel" ]; then
            mkdir -p "$(dirname "$_g_dst")"
            cp -f "$SRC_ROOT/$_g_rel" "$_g_dst" || return 1
            case "$_g_dst" in *.apk) chmod 0644 "$_g_dst" ;; *) chmod 0755 "$_g_dst" ;; esac
            printf '  + %-34s <- %s\n' "$_g_label" "$_g_rel"
            return 0
        fi
    done
    return 1
}

ver=$(grep -m1 '^version=' "$MODULE_DIR/module.prop" | cut -d= -f2)
count=0
missing=""
IFS_OLD=$IFS
IFS=,
for abi in $ABIS; do
    IFS=$IFS_OLD
    sfx=$(abi_suffix "$abi") || { missing="$missing unknown-abi:$abi"; continue; }

    grab "$STAGE/zapret/nfqws-$sfx" "zapret/nfqws-$sfx" \
        "zapret/nfqws-$sfx" "nfqws-$sfx" "zapret/nfqws" "nfqws" || missing="$missing nfqws-$sfx"
    grab "$STAGE/zapret/nfqws2-$sfx" "zapret/nfqws2-$sfx" \
        "zapret/nfqws2-$sfx" "nfqws2-$sfx" "zapret/nfqws2" "nfqws2" || missing="$missing nfqws2-$sfx"

    case "$abi" in
        aarch64) dsfx=arm64 ;;
        arm)     dsfx=arm ;;
        x86)     dsfx=i386 ;;
        x86_64)  dsfx=x86_64 ;;
    esac
    grab "$STAGE/dnscrypt/dnscrypt-proxy-$dsfx" "dnscrypt/dnscrypt-proxy-$dsfx" \
        "dnscrypt/dnscrypt-proxy-$dsfx" "dnscrypt-proxy-$dsfx" \
        "dnscrypt/dnscrypt-proxy" "dnscrypt-proxy" || missing="$missing dnscrypt-proxy-$dsfx"

    # curl uses "-x86_64" where nfqws uses "-x86_x64", so try both spellings
    grab "$STAGE/curl-$sfx" "curl-$sfx" \
        "curl-$sfx" "curl-$abi" "curl" || missing="$missing curl-$sfx"
    count=$((count + 1))
done
IFS=$IFS_OLD

grab "$STAGE/system/app/VpnHotspot.apk" "system/app/VpnHotspot.apk" \
    "system/app/VpnHotspot.apk" "VpnHotspot.apk" || missing="$missing VpnHotspot.apk"

# --- 4) verdict ------------------------------------------------------------
# A working install needs the engine for the ABI it runs on. Everything else
# degrades gracefully (the installer disables the DNS half when the proxy is
# missing), so it is reported but does not block the build.
engine_any=0
for f in "$STAGE"/zapret/nfqws-* "$STAGE"/zapret/nfqws2-*; do
    [ -s "$f" ] && engine_any=$((engine_any + 1))
done
if [ "$engine_any" = "0" ]; then
    echo "! no engine binary (nfqws / nfqws2) found in $SRC_ROOT" >&2
    exit 1
fi
if [ -n "$missing" ]; then
    echo "! incomplete bundle:$missing"
    [ "$STRICT" = "1" ] && { echo "! --strict: aborting" >&2; exit 1; }
fi

if ls "$STAGE"/zapret/nfqws-* >/dev/null 2>&1; then
    echo "- offline package will contain nfqws (zapret1)"
fi
if ls "$STAGE"/zapret/nfqws2-* >/dev/null 2>&1; then
    echo "- offline package will contain nfqws2 (zapret2)"
fi
if ! ls "$STAGE"/system/app/VpnHotspot.apk >/dev/null 2>&1; then
    echo "- no VpnHotspot.apk: the tethering feature stays unavailable"
fi

# --- 5) marker -------------------------------------------------------------
# The installer treats a module tree that carries this file as self-contained:
# it never tries to download anything, whatever config/binary-source says.
{
    echo "offline bundle (binaries inside)"
    echo "version=$ver"
    echo "abis=$count"
    echo "built=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"
} > "$STAGE/offline-bundle"

# --- 6) zip ----------------------------------------------------------------
[ -n "$OUT" ] || OUT="$REPO_DIR/zapret-pocket-offline.zip"
rm -f "$OUT"
( cd "$STAGE" && zip -r -q -X "$OUT" . -x '.*' ) || { echo "! zip failed" >&2; exit 1; }

size=$(wc -c < "$OUT" | tr -d ' ')
echo
echo "- $OUT"
echo "  version : $ver"
echo "  abis    : $count"
echo "  size    : $((size / 1024)) KB"
if command -v sha256sum >/dev/null 2>&1; then
    echo "  sha256  : $(sha256sum "$OUT" | cut -d' ' -f1)"
elif command -v shasum >/dev/null 2>&1; then
    echo "  sha256  : $(shasum -a 256 "$OUT" | cut -d' ' -f1)"
fi
echo
echo "This zip installs without network: the binaries are inside."
