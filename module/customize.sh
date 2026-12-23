#!/system/bin/sh

MODPATH="${MODPATH:-$PWD}"
FINALMODPATH="/data/adb/modules/zapret"
MODUPDATEPATH="/data/adb/modules_update/zapret"
APKMODPATH="$MODPATH/system/app/VpnHotspot.apk"
APKPATH="$APKMODPATH"
PACKAGENAME="be.mygod.vpnhotspot"
COMMON_SH=""

ui_print "- Mounting /data"
mount -o remount,rw /data >/dev/null 2>&1 || true

if [ -f "$MODUPDATEPATH/common.sh" ]; then
  COMMON_SH="$MODUPDATEPATH/common.sh"
elif [ -f "$MODPATH/common.sh" ]; then
  COMMON_SH="$MODPATH/common.sh"
elif [ -f "./common.sh" ]; then
  COMMON_SH="./common.sh"
else
  abort "! common.sh not found"
fi

. "$COMMON_SH"

command -v iptables >/dev/null 2>&1 || abort "! iptables: Not found"
ui_print "- iptables: Found"

HAS_IP6TABLES=1
if command -v ip6tables >/dev/null 2>&1; then
  ui_print "- ip6tables: Found"
else
  ui_print "! ip6tables: Not found, IPv6 features will be skipped"
  HAS_IP6TABLES=0
fi

grep -q 'NFQUEUE' /proc/net/ip_tables_targets || abort "! iptables NFQUEUE: Not found"
ui_print "- iptables NFQUEUE: Found"

if [ "$HAS_IP6TABLES" = "1" ]; then
  grep -q 'NFQUEUE' /proc/net/ip6_tables_targets || ui_print "! ip6tables NFQUEUE: Not found, IPv6 interception disabled"
fi

ABI="$(grep_get_prop ro.product.cpu.abi)"
case "$ABI" in
  arm64-v8a)    BINARY="nfqws-aarch64"; BINARY_NFQWS2="nfqws2-aarch64"; BINARY2="dnscrypt-proxy-arm64"; BINARY3="curl-aarch64" ;;
  x86_64)       BINARY="nfqws-x86_x64"; BINARY_NFQWS2="nfqws2-x86_x64"; BINARY2="dnscrypt-proxy-x86_64"; BINARY3="curl-x86_64" ;;
  armeabi-v7a)  BINARY="nfqws-arm";     BINARY_NFQWS2="nfqws2-arm";     BINARY2="dnscrypt-proxy-arm";     BINARY3="curl-arm" ;;
  x86)          BINARY="nfqws-x86";     BINARY_NFQWS2="nfqws2-x86";     BINARY2="dnscrypt-proxy-i386";    BINARY3="curl-x86" ;;
  *)            abort "! Unsupported architecture: $ABI" ;;
esac
ui_print "- Device architecture: $ABI"

preserve_user_data_for_update() {
  [ -d "$MODUPDATEPATH" ] || return 0
  [ -d "$FINALMODPATH" ] || return 0

  mkdir -p "$MODUPDATEPATH/config" "$MODUPDATEPATH/list"

  cp -af "$FINALMODPATH/config/." "$MODUPDATEPATH/config/" 2>/dev/null || true
  cp -af "$FINALMODPATH/list/list-general-user.txt" "$MODUPDATEPATH/list/list-general-user.txt" 2>/dev/null || true
  cp -af "$FINALMODPATH/list/list-exclude-user.txt" "$MODUPDATEPATH/list/list-exclude-user.txt" 2>/dev/null || true
  cp -af "$FINALMODPATH/list/ipset-all-user.txt" "$MODUPDATEPATH/list/ipset-all-user.txt" 2>/dev/null || true
  cp -af "$FINALMODPATH/list/ipset-exclude-user.txt" "$MODUPDATEPATH/list/ipset-exclude-user.txt" 2>/dev/null || true
  cp -af "$FINALMODPATH/list/ipset-wssize-user.txt" "$MODUPDATEPATH/list/ipset-wssize-user.txt" 2>/dev/null || true

  # v75 supervision settings live in config/, so they are preserved together with
  # everything else. User reachability targets are preserved explicitly because
  # they are user data even though they sit in config/.
  cp -af "$FINALMODPATH/config/targets.txt" "$MODUPDATEPATH/config/targets.txt" 2>/dev/null || true
  cp -af "$FINALMODPATH/config/guard-whitelist" "$MODUPDATEPATH/config/guard-whitelist" 2>/dev/null || true

  # User overlays for the dnscrypt lists (cloaking / blocked-names / blocked-ips)
  mkdir -p "$MODUPDATEPATH/dnscrypt"
  cp -af "$FINALMODPATH/dnscrypt/cloaking-rules-user.txt" "$MODUPDATEPATH/dnscrypt/cloaking-rules-user.txt" 2>/dev/null || true
  cp -af "$FINALMODPATH/dnscrypt/blocked-names-user.txt" "$MODUPDATEPATH/dnscrypt/blocked-names-user.txt" 2>/dev/null || true
  cp -af "$FINALMODPATH/dnscrypt/blocked-ips-user.txt" "$MODUPDATEPATH/dnscrypt/blocked-ips-user.txt" 2>/dev/null || true

}
preserve_user_data_for_update

import_updated_lists() {
  [ -d "$MODUPDATEPATH" ] || return 0
  mkdir -p "$CONFIG_DIR" "$LIST_DIR"
  cp -af "$MODUPDATEPATH/config/." "$CONFIG_DIR/" 2>/dev/null || true
  cp -af "$MODUPDATEPATH/list/." "$LIST_DIR/" 2>/dev/null || true
  cp -af "$MODUPDATEPATH/lists/." "$LIST_DIR/" 2>/dev/null || true
  cp -af "$MODUPDATEPATH/ipset/." "$IPSET_DIR/" 2>/dev/null || true
}
import_updated_lists

# ---------------------------------------------------------------------------
# Android binaries
#
# They are compiled in CI (zapret/nfqws for four ABIs, zapret/nfqws2,
# dnscrypt/dnscrypt-proxy, curl, VpnHotspot.apk) and are deliberately kept out of
# Git, so a source-only zip carries none of them. Before giving up, look for the
# very same binaries on the device: they only ever come from this project, and a
# previous install, a half-made one or a folder the user prepared by hand all
# work. Both the final names (nfqws) and the ABI names (nfqws-aarch64) are
# accepted, and every module directory is searched, not just this module's.
# ---------------------------------------------------------------------------
build_binary_dirs() {
  BIN_DIRS="$FINALMODPATH $MODUPDATEPATH ${EXTRA_BIN_DIRS:-}"
  for _bd in /data/adb/modules/* /data/adb/modules_update/*; do
    [ -d "$_bd" ] && BIN_DIRS="$BIN_DIRS $_bd"
  done
  BIN_DIRS="$BIN_DIRS /sdcard/zapret-bins /sdcard/Download/zapret-bins /data/local/tmp/zapret-bins"
}

# adopt_binary <dest-in-module> <label> <relative-candidate>...
adopt_binary() {
  _ab_dst="$1"
  _ab_label="$2"
  shift 2
  [ -s "$_ab_dst" ] && return 0
  for _ab_dir in $BIN_DIRS; do
    for _ab_rel in "$@"; do
      [ -f "$_ab_dir/$_ab_rel" ] || continue
      case "$_ab_rel" in *.apk) ;; *) [ -s "$_ab_dir/$_ab_rel" ] || continue ;; esac
      mkdir -p "$(dirname "$_ab_dst")" 2>/dev/null || true
      cp -f "$_ab_dir/$_ab_rel" "$_ab_dst" 2>/dev/null || continue
      case "$_ab_dst" in *.apk) chmod 0644 "$_ab_dst" 2>/dev/null ;; *) chmod 0755 "$_ab_dst" 2>/dev/null ;; esac
      ui_print "- $_ab_label adopted from $_ab_dir/$_ab_rel"
      return 0
    done
  done
  return 1
}

adopt_binaries() {
  build_binary_dirs
  adopt_binary "$ZAPRET_DIR/$BINARY" nfqws \
    "zapret/$BINARY" "zapret/nfqws" "$BINARY" nfqws
  adopt_binary "$ZAPRET_DIR/$BINARY_NFQWS2" nfqws2 \
    "zapret/$BINARY_NFQWS2" "zapret/nfqws2" "$BINARY_NFQWS2" nfqws2
  adopt_binary "$DNSCRYPT_DIR/$BINARY2" dnscrypt-proxy \
    "dnscrypt/$BINARY2" "dnscrypt/dnscrypt-proxy" "$BINARY2" dnscrypt-proxy
  adopt_binary "$MODPATH/$BINARY3" curl \
    "$BINARY3" curl
  adopt_binary "$APKMODPATH" VpnHotspot.apk \
    "system/app/VpnHotspot.apk" VpnHotspot.apk
}
adopt_binaries

# ---------------------------------------------------------------------------
# v80: still nothing? fetch a binary build of this module
#
# The binaries only ever exist in a build of this project (CI output), so when
# the device has none, the cheapest correct move is to download one and take the
# binaries out of it. The phone almost always has network at install time, and
# the managers ship busybox (wget/unzip), so this works before the module - and
# therefore before its own curl - exists.
#
# Only the binaries are taken: scripts, config and lists from the downloaded
# build are ignored. config/binary-source overrides the URL (one line, "#" or
# empty = default) and config/fetch-binaries=0 turns the download off entirely.
# ---------------------------------------------------------------------------
DEFAULT_BINARY_SOURCE="https://github.com/sevcator/zapret-pocket/releases/download/74/zapret-pocket.zip"

download_binaries() {
  [ -f "$ZAPRET_DIR/$BINARY" ] && [ -f "$DNSCRYPT_DIR/$BINARY2" ] && [ -f "$MODPATH/$BINARY3" ] && return 0
  if [ "$(cat "$MODPATH/config/fetch-binaries" 2>/dev/null)" = "0" ]; then
    ui_print "- binary download disabled (config/fetch-binaries=0)"
    return 0
  fi

  _db_url="$(head -n1 "$MODPATH/config/binary-source" 2>/dev/null | tr -d '\r')"
  case "$_db_url" in
    ""|\#*) _db_url="$DEFAULT_BINARY_SOURCE" ;;
  esac

  _db_root="${TMPDIR:-/data/local/tmp}/zpt-binaries"
  _db_zip="$_db_root/build.zip"
  _db_x="$_db_root/unpacked"
  rm -rf "$_db_root" 2>/dev/null || true
  mkdir -p "$_db_x" 2>/dev/null || { ui_print "- no writable temp dir, skipping download"; return 0; }

  ui_print "- binaries not found on the device, downloading a binary build"
  ui_print "  $_db_url"
  _db_ok=0
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 2 --connect-timeout 15 -o "$_db_zip" "$_db_url" && _db_ok=1
  fi
  if [ "$_db_ok" = "0" ] && command -v wget >/dev/null 2>&1; then
    wget -q -T 30 -O "$_db_zip" "$_db_url" && _db_ok=1
  fi
  if [ "$_db_ok" = "0" ] && [ -x "$(command -v busybox)" ]; then
    busybox wget -q -O "$_db_zip" "$_db_url" 2>/dev/null && _db_ok=1
  fi
  if [ "$_db_ok" = "0" ] || [ ! -s "$_db_zip" ]; then
    ui_print "! download failed (no network, blocked URL or no wget/curl)"
    rm -rf "$_db_root" 2>/dev/null || true
    return 0
  fi

  _db_unzip=0
  if command -v unzip >/dev/null 2>&1; then
    unzip -o -q "$_db_zip" -d "$_db_x" && _db_unzip=1
  fi
  if [ "$_db_unzip" = "0" ] && [ -x "$(command -v busybox)" ]; then
    busybox unzip -o -q "$_db_zip" -d "$_db_x" 2>/dev/null && _db_unzip=1
  fi
  if [ "$_db_unzip" = "0" ]; then
    ui_print "! downloaded file could not be unpacked (no unzip)"
    rm -rf "$_db_root" 2>/dev/null || true
    return 0
  fi

  # The build may keep the module at the archive root or under module/.
  EXTRA_BIN_DIRS="$_db_x $_db_x/module"
  adopt_binaries
  rm -rf "$_db_root" 2>/dev/null || true
  return 0
}
# A pack built with tools/pack-offline.sh carries the binaries itself and says
# so; such an install must not touch the network at all.
if [ -f "$MODPATH/offline-bundle" ]; then
  ui_print "- offline bundle: binaries are inside, no download needed"
else
  download_binaries
fi

# Stop before touching anything else when an engine binary is still missing: a
# half-installed module (Private DNS off, tether offload on, no engine) is worse
# than a clean failure, and the message has to say what actually works.
require_binaries() {
  _rb_missing=""
  if [ ! -f "$ZAPRET_DIR/$BINARY" ] && [ ! -f "$ZAPRET_DIR/$BINARY_NFQWS2" ]; then
    _rb_missing="$_rb_missing $BINARY(nfqws)"
  fi
  [ -z "$_rb_missing" ] && return 0

  ui_print "! Missing binaries:$_rb_missing"
  ui_print "! This zip is the module CODE only - nfqws/nfqws2/dnscrypt-proxy/curl"
  ui_print "! are compiled by the project's CI and are not committed to Git."
  ui_print "! Nothing was changed on the device. Flash again after ONE of these:"
  ui_print "!  0) the automatic download did not work - check the URL in"
  ui_print "!     config/binary-source and that the device has network,"
  ui_print "!  1) put the binaries in /sdcard/zapret-bins/ (zapret/, dnscrypt/, curl-*)"
  ui_print "!     - copy them from any working install of this module,"
  ui_print "!  2) flash a binary build of this module first (or over this one),"
  ui_print "!  3) enable GitHub Actions (Settings > Actions > Allow all actions) and"
  ui_print "!     use the zapret-pocket.zip that the Build Module workflow publishes."
  abort "! Missing binaries$_rb_missing"
}
require_binaries

if pm list packages | grep -q "$PACKAGENAME"; then
  ui_print "- VpnHotspot is already installed"
  rm -rf "$(dirname "$APKPATH")"
else
  # Android 9+ requires `pm install` to read the APK from a location the system
  # PackageManager can access under enforcing SELinux. The module staging dir is
  # not readable by system_server, so copy the APK into /data/local/tmp first.
  APKTMP="/data/local/tmp/VpnHotspot-install.apk"
  cp -f "$APKPATH" "$APKTMP" 2>/dev/null
  chmod 0644 "$APKTMP" 2>/dev/null
  chcon u:object_r:shell_data_file:s0 "$APKTMP" 2>/dev/null || true
  if pm install "$APKTMP" >/dev/null 2>&1; then
    ui_print "- VpnHotspot installed"
    rm -f "$APKTMP"
    rm -rf "$(dirname "$APKPATH")"
  else
    ui_print "! VpnHotspot installation failed (incompatible Android version?)"
    rm -f "$APKTMP"
    # Leave the APK under system/app as a systemized fallback for the boot scan.
  fi
fi

ui_print "- Disabling Private DNS"
settings put global private_dns_mode off >/dev/null 2>&1 || true

ui_print "- Disabling tether offload"
settings put global tether_offload_disabled 1 >/dev/null 2>&1 || true

sanitize_scripts() {
  SCRIPT_DIRS="$MODPATH $ZAPRET_DIR $STRATEGY_DIR $DNSCRYPT_DIR $CONFIG_DIR $LIST_DIR $MODPATH/system/bin"
  for DIR in $SCRIPT_DIRS; do
    for FILE in "$DIR"/*.sh "$DIR"/zapret; do
      [ -f "$FILE" ] && sed -i 's/\r$//' "$FILE"
    done
  done
}
sanitize_scripts

prepare_binaries() {
  # The engine is the one thing that cannot be missing: either zapret1 (nfqws)
  # or zapret2 (nfqws2) has to be there.
  if [ ! -f "$ZAPRET_DIR/$BINARY" ] && [ ! -f "$ZAPRET_DIR/$BINARY_NFQWS2" ]; then
    abort "! Missing zapret binary: $ZAPRET_DIR/$BINARY (flash a CI-built zip, flash over an existing install, or let the installer fetch one)"
  fi
  [ -f "$ZAPRET_DIR/$BINARY" ] && mv "$ZAPRET_DIR/$BINARY" "$ZAPRET_DIR/nfqws"

  # v81: dnscrypt-proxy and curl are features, not prerequisites. A bundle that
  # carries only the engine is still a working module, so degrade instead of
  # refusing to install: the DNS half is switched off (and can be switched back
  # on after the binary appears) and curl-dependent extras stay unavailable.
  if [ -f "$DNSCRYPT_DIR/$BINARY2" ]; then
    mv "$DNSCRYPT_DIR/$BINARY2" "$DNSCRYPT_DIR/dnscrypt-proxy"
  else
    mkdir -p "$MODPATH/config" 2>/dev/null || true
    printf '0\n' > "$MODPATH/config/dnscrypt" 2>/dev/null || true
    ui_print "! dnscrypt-proxy is not bundled - DNS half disabled (config/dnscrypt=0)"
    ui_print "  re-enable it with: zapret setup dnscrypt 1 once the binary is present"
  fi
  if [ -f "$MODPATH/$BINARY3" ]; then
    mv "$MODPATH/$BINARY3" "$MODPATH/curl"
  else
    ui_print "! curl is not bundled - speed tests / ipset download stay unavailable"
  fi

  # zapret2 engine (nfqws2). Optional: ZAPRET=1 strategies still work without it,
  # so a missing nfqws2 is a warning, not a fatal abort.
  if [ -f "$ZAPRET_DIR/$BINARY_NFQWS2" ]; then
    mv "$ZAPRET_DIR/$BINARY_NFQWS2" "$ZAPRET_DIR/nfqws2"
    ui_print "- zapret2 engine: installed (nfqws2)"
  else
    ui_print "! zapret2 engine (nfqws2) not bundled — ZAPRET=2 strategies will be unavailable"
  fi

  rm -f "$ZAPRET_DIR/nfqws-"*
  rm -f "$ZAPRET_DIR/nfqws2-"*
  rm -f "$DNSCRYPT_DIR/dnscrypt-proxy-"*
  rm -f "$MODPATH"/curl-*
}
prepare_binaries

# v75: supervision layer (guard / watchdog / autopilot) must be executable.
if [ -d "$MODPATH/core" ]; then
  chmod 0755 "$MODPATH/core" 2>/dev/null || true
  for _core_file in "$MODPATH"/core/*.sh; do
    [ -f "$_core_file" ] && chmod 0755 "$_core_file" 2>/dev/null
  done
  ui_print "- supervision layer: installed"
fi

set_perm_recursive "$MODPATH" 0 2000 0755 0755

# Seed the v75 defaults (engine=zapret2/general_z2, guard + watchdog on) and
# apply the battery/SGKill exemptions once, right now, so the root manager is
# already protected during the very first boot after install.
if [ -f "$MODPATH/common.sh" ]; then
  . "$MODPATH/common.sh"
  ensure_layout
  ensure_default_config
  if [ -f "$MODPATH/core/guard.sh" ]; then
    sh "$MODPATH/core/guard.sh" apply >/dev/null 2>&1 || true
    _gm="$(cat "$MODPATH/config/root-manager" 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
    [ -n "$_gm" ] && ui_print "- root manager detected: $_gm"
  fi
  _def_strategy="$(cat "$MODPATH/config/current-strategy" 2>/dev/null)"
  _def_engine=1
  if [ -f "$MODPATH/strategy/$_def_strategy.sh" ]; then
    _def_e="$(grep -oE 'ZAPRET=[12]' "$MODPATH/strategy/$_def_strategy.sh" 2>/dev/null | tail -1 | sed 's/ZAPRET=//')"
    [ -n "$_def_e" ] && _def_engine="$_def_e"
  fi
  ui_print "- default engine: zapret$_def_engine ($_def_strategy)"
fi

# ---------------------------------------------------------------------------
# v78: KernelSU hot install - the module is live before the installer exits
#
# KernelSU (and KernelSU-Next) can apply a module immediately: customize.sh
# exports MODULE_HOT_INSTALL_REQUEST and MODULE_HOT_RUN_SCRIPT, the manager swaps
# /data/adb/modules/zapret for the new version right after the installer returns
# and then runs the script. WebUI, action.sh and module.prop are effective at
# once; only system/ and the boot scripts wait for the next boot - and this
# module does not depend on either (the engine is started by a script, not by a
# mount, and the APK is installed with `pm install`).
#
# Magisk and APatch have no hot install. There `zapret activate` does the same
# thing by hand: it promotes the staged copy and starts it. The message below
# tells the user exactly that instead of "reboot to continue".
# ---------------------------------------------------------------------------
request_hot_install() {
  case "$(cat "$MODPATH/config/hot-install" 2>/dev/null)" in
    0) ui_print "- hot install disabled in config (config/hot-install)" ; return 0 ;;
  esac
  case "${KSU_HAS_HOT_INSTALL:-}" in
    true|TRUE|1|yes) ;;
    *)
      ui_print "- this manager has no hot install (Magisk/APatch): the module is installed,"
      ui_print "  run 'su -c \"sh /data/adb/modules/zapret/system/bin/zapret activate\"' to start it now"
      return 0
      ;;
  esac
  [ -f "$MODPATH/hotinstall.sh" ] || return 0
  export MODULE_HOT_INSTALL_REQUEST=true
  export MODULE_HOT_RUN_SCRIPT=hotinstall.sh
  ui_print "- hot install requested: engine and WebUI are live right after this installer (no reboot)"
  return 0
}
request_hot_install

# ---------------------------------------------------------------------------
# v76: live takeover (no reboot needed after install/update)
#
# This script runs from the staging directory (modules_update), which is renamed
# into place only AFTER the installer exits — so the new code cannot be started
# from here. Worse, the previous version is still running from
# /data/adb/modules/zapret at this moment, with the exact paths we just
# overwrote.
#
# A small waiter therefore fires as soon as the new module.prop appears and asks
# the freshly installed CLI to take over: stop the old runtime, drop stale
# pids/state, start the new one. config/ is never touched, so the user keeps the
# strategy, lists and options, and `service.sh` starts the same stack again on
# the next boot.
# ---------------------------------------------------------------------------
schedule_live_takeover() {
  _slt_code="$(grep -m1 '^versionCode=' "$MODPATH/module.prop" 2>/dev/null | cut -d= -f2)"
  case "$_slt_code" in ''|*[!0-9]*) return 0 ;; esac
  _slt_script="/data/local/tmp/zpt-live-takeover.sh"

  {
    echo '#!/system/bin/sh'
    echo "TARGET='$_slt_code'"
    echo 'i=0'
    echo 'while [ "$i" -lt 120 ]; do'
    echo "  v=\"\$(grep -m1 '^versionCode=' /data/adb/modules/zapret/module.prop 2>/dev/null | cut -d= -f2)\""
    echo '  [ "$v" = "$TARGET" ] && break'
    echo '  sleep 2'
    echo '  i=$((i+1))'
    echo 'done'
    echo '[ "$v" = "$TARGET" ] || exit 1'
    echo 'exec sh /data/adb/modules/zapret/system/bin/zapret install --live'
  } > "$_slt_script" 2>/dev/null

  if [ -s "$_slt_script" ]; then
    chmod 0755 "$_slt_script" 2>/dev/null || true
    spawn_detached "sh '$_slt_script'"
    ui_print "- live takeover scheduled (no reboot needed)"
  fi
  return 0
}
schedule_live_takeover

ui_print "* zapret-pocket-trio | webui by Muhammed Ali *"
