#!/system/bin/sh
# Volume-key action in the Magisk / KernelSU manager.
#
# Acts as a start/stop toggle and then prints a one-screen summary, because the
# most common question after "it stopped working" is "what is actually up?".

MODPATH="/data/adb/modules/zapret"
echo "! Please wait, this action takes some time"

status="$(sh "$MODPATH/system/bin/zapret" status 2>/dev/null)"

case "$status" in
    running)
        sh "$MODPATH/system/bin/zapret" stop
        ;;
    degraded)
        echo "! Detected degraded state, restarting service"
        sh "$MODPATH/system/bin/zapret" restart
        ;;
    *)
        sh "$MODPATH/system/bin/zapret" start
        ;;
esac

echo ""
sh "$MODPATH/system/bin/zapret" info 2>/dev/null | sed 's/^/  /'
echo ""
sh "$MODPATH/system/bin/zapret" health 2>/dev/null | sed 's/^/  /'
echo ""
# A suspension (VPN / open Wi-Fi / captive portal) looks exactly like "stopped"
# in the summary above, so name it explicitly.
if [ -s "$MODPATH/config/pause" ]; then
    echo "- Suspended by: $(cat "$MODPATH/config/pause" 2>/dev/null) (zapret stays off until the condition clears)"
    echo ""
fi
echo "- Tip: 'zapret autopilot quick' finds a working strategy for this network"
