#!/bin/sh
# SPDX-License-Identifier: MIT
# fan-persist-test.sh — does the DG2 user fan table survive a power event?
# Appends to evidence/fan-persist.log. Reading: after the event, the FIRST
# tach read tells (the firmware slews ~50 rpm/s, so ~2100 rpm on the first
# read means the fan never stopped; 0 then a ramp means the table survived
# but the fan was parked; 0 that stays 0 for 60 s means the table is gone).
#
#   arm            root   set a flat 50 % table (~2100 rpm), wait for it, log
#   check          user   read the tach at once, then every 5 s for 60 s, log
#   s2idle         root   arm, switch mem_sleep to s2idle, suspend; on wake
#                         check and restore 'deep'      (question 2)
#   reboot         root   arm, then reboot; run 'check' at the greeter/first
#                         login                          (question 3)
#   unbind         root   arm, unbind xe for 15 s, rebind, check; run with NO
#                         compositor on the card (TTY or SSH after logout)
#                                                       (question 11)
set -u
PATH=/run/wrappers/bin:/run/current-system/sw/bin:$PATH
D=$(cd "$(dirname "$0")" && pwd)
XF=$D/../xe-fan
LOG=$D/../evidence/fan-persist.log
CARD=""
for c in /sys/class/drm/card*; do
	[ "$(basename "$(readlink -f "$c/device/driver" 2>/dev/null)")" = xe ] && [ -d "$c/device/hwmon" ] && { CARD=$c; break; }
done
[ -n "$CARD" ] || { echo "no xe card bound"; exit 1; }
DEV=$CARD/device
BDF=$(basename "$(readlink -f "$DEV")")
H=$(ls -d "$DEV"/hwmon/hwmon* | head -1)
log() { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG"; }
fan() { cat "$H/fan1_input"; }

arm() {
	log "== arm ($1): set 50"
	"$XF" set 50 >>"$LOG" 2>&1 || { log "set failed"; exit 1; }
	t=0; while [ $t -lt 90 ]; do sleep 5; t=$((t+5)); f=$(fan); log "   t+${t}s fan1=$f"; [ "$f" -gt 1900 ] && break; done
	# reuse the last sample: a second fan1_input read within a second returns 0 (tach delta needs an interval)
	log "   armed at fan1=$f pkg=$(cat "$H/temp2_input") rs=$(cat "$DEV/power/runtime_status")"
}
check() {
	log "== check ($1): first read"
	# the very first fan1_input after a resume is a stale driver delta (6196 seen after s2idle); read twice
	fan >/dev/null; sleep 1
	log "   FIRST READ fan1=$(fan) rs=$(cat "$DEV/power/runtime_status") uptime=$(cut -d' ' -f1 /proc/uptime)s"
	t=0; while [ $t -lt 60 ]; do sleep 5; t=$((t+5)); log "   t+${t}s fan1=$(fan)"; done
	log "   ~2100 at once => kept & spinning | 0 then ramp => kept, fan parked | 0 stays => table lost"
}

case "${1:-}" in
arm) arm manual ;;
check) check "${2:-manual}" ;;
s2idle)
	prev=$(sed 's/.*\[\(.*\)\].*/\1/' /sys/power/mem_sleep)
	arm s2idle
	log "   mem_sleep was [$prev]; switching to s2idle and suspending — wake the machine with the keyboard"
	echo s2idle > /sys/power/mem_sleep
	sync; systemctl suspend; sleep 8
	log "== resumed from s2idle (mem_sleep now $(cat /sys/power/mem_sleep))"
	check s2idle
	echo "$prev" > /sys/power/mem_sleep; log "   mem_sleep restored to $(cat /sys/power/mem_sleep)"
	"$XF" auto >>"$LOG" 2>&1; log "   stock curve restored"
	;;
reboot)
	arm reboot
	log "   rebooting; run '$0 check reboot' as soon as you are logged in"
	sync; systemctl reboot
	;;
unbind)
	pgrep -x scroll >/dev/null && { log "refusing: a compositor is running on the card"; exit 1; }
	arm unbind
	log "   unbinding xe from $BDF for 15 s"
	echo -n "$BDF" > /sys/bus/pci/drivers/xe/unbind; sleep 15
	echo -n "$BDF" > /sys/bus/pci/drivers/xe/bind; sleep 3
	H=$(ls -d /sys/bus/pci/devices/"$BDF"/hwmon/hwmon* | head -1); DEV=/sys/bus/pci/devices/$BDF
	check unbind
	"$XF" auto >>"$LOG" 2>&1; log "   stock curve restored"
	;;
*) sed -n '2,17p' "$0"; exit 1 ;;
esac
