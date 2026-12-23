#!/system/bin/sh
# ---------------------------------------------------------------------------
# KernelSU / KernelSU-Next hot install hook
#
# customize.sh asks for a hot install (MODULE_HOT_INSTALL_REQUEST +
# MODULE_HOT_RUN_SCRIPT), so the manager swaps /data/adb/modules/zapret for the
# new version immediately and then runs this file - once, from the new module
# directory, with the installer waiting at most 30 seconds.
#
# KernelSU does NOT run the boot scripts on a hot install, and it does not stop
# the old version for us. That is exactly what `install --live` does: stop the
# old runtime, drop stale pids/state, start the new code, keep config/ and the
# lists. It returns immediately (the takeover runs detached), which keeps us well
# inside the 30 s budget.
# ---------------------------------------------------------------------------
MODPATH="$(cd "$(dirname "$0")" 2>/dev/null && pwd)"
[ -n "$MODPATH" ] || MODPATH="/data/adb/modules/zapret"

echo "- hot install: taking over the running stack (no reboot)"
sh "$MODPATH/system/bin/zapret" install --live
echo "- hot install: done - the new version is starting in the background"
