set -u
# SPDX-License-Identifier: MIT
PATH=/run/wrappers/bin:/run/current-system/sw/bin:$PATH
D=$(cd "$(dirname "$0")" && pwd)
XF=$D/../xe-fan
CARD=""
for c in /sys/class/drm/card*; do
	[ "$(basename "$(readlink -f "$c/device/driver" 2>/dev/null)")" = xe ] && [ -d "$c/device/hwmon" ] && { CARD=$c; break; }
done
[ -n "$CARD" ] || { echo "no xe card"; exit 1; }
DEV=$CARD/device
H=$(ls -d "$DEV"/hwmon/hwmon* | head -1)
SOCK=${SCROLLSOCK:-$(ls /run/user/1000/scroll-ipc.*.sock 2>/dev/null | head -1)}
STAMP=$(date +%Y%m%d-%H%M%S)
LOG=$D/../evidence/fan-questions4-$STAMP.log

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG"; }
tC() { echo $(( $(cat "$H/$1") / 1000 )); }
fan() { cat "$H/fan1_input"; }
samp() { log "   t+${1}s fan1=$(fan) pkg=$(tC temp2_input)C vram=$(tC temp3_input)C rs=$(cat "$DEV/power/runtime_status")"; }
watch() { n=$1; s=${2:-5}; t=0; while [ $t -lt "$n" ]; do sleep "$s"; t=$((t+s)); samp $t; done; }
stats() { n=$1; s=${2:-5}; t=0; min=999999; max=0; sum=0; k=0; lsum=0; lk=0
	while [ $t -lt "$n" ]; do sleep "$s"; t=$((t+s)); f=$(fan); sum=$((sum+f)); k=$((k+1))
		[ $t -gt $((n/2)) ] && { lsum=$((lsum+f)); lk=$((lk+1)); }
		[ "$f" -lt $min ] && min=$f; [ "$f" -gt $max ] && max=$f
		log "   t+${t}s fan1=$f pkg=$(tC temp2_input)C vram=$(tC temp3_input)C"; done
	log "   STATS min=$min mean=$((sum/k)) max=$max settled=$((lsum/lk))"; }
display() { [ -n "$SOCK" ] && scrollmsg -s "$SOCK" "output * power $1" >/dev/null 2>&1; log "display power $1"; }
cleanup() { display on; "$XF" auto >>"$LOG" 2>&1; log "cleanup: stock curve restored"; }
trap cleanup EXIT INT TERM
curve() { log "-- curve $1"; "$XF" curve "$1" >>"$LOG" 2>&1 || log "curve failed"; }
raw() { log "raw 0x7d $*"; "$XF" raw 0x7d "$@" 2>&1 | tee -a "$LOG"; }

log "== fan-questions4 $STAMP card=$CARD hwmon=$H"; samp 0
# q15 — which sensor, interpolation, hysteresis. Uses 3+ point tables because
# the last point is a sentinel (batches 2-3). At idle pkg ~37 C, vram ~44 C.
GL=$D/gpuload; USER_NAME=${SUDO_USER:-$(logname 2>/dev/null || id -un)}; GLPID=""
start_load() { runuser -u "$USER_NAME" -- env OCL_ICD_VENDORS=/run/opengl-driver/etc/OpenCL/vendors "$GL" "$1" >>"$LOG" 2>&1 & GLPID=$!; log "gpuload $1 s started"; }
stop_load() { [ -n "$GLPID" ] && { kill "$GLPID" 2>/dev/null; wait "$GLPID" 2>/dev/null; GLPID=""; log "gpuload stopped"; }; }
q15() {
	log "#### Q15 sensor identity"
	log "-- a: 0:0,100:100,110:100 -> fan % equals the reading (Q7 map: 35 % ~1350, 40 % ~1573, 50 % ~2026)"; curve "0:0,100:100,110:100"; stats 75 5
	log "-- b: 0:30,40:30,41:100,110:100 -> 30 % if reading < 40 (package), 100 % if >= 41 (VRAM)"; curve "0:30,40:30,41:100,110:100"; stats 75 5
	log "-- c: 0:30,50:30,51:100,110:100 -> 30 % expected (no sensor at 51+)"; curve "0:30,50:30,51:100,110:100"; stats 75 5
	log "-- d: 0:30,80:100,110:100 -> interpolation ~60 % at 37 C vs step 30 %"; curve "0:30,80:100,110:100"; stats 75 5
	log "#### Q15e hysteresis: fan % = reading, under load then cooling (pkg,vram,fan every 3 s)"
	curve "0:0,100:100,110:100"; sleep 30
	start_load 240; t=0
	while [ $t -lt 240 ]; do sleep 3; t=$((t+3)); log "   load t+${t}s fan1=$(fan) pkg=$(tC temp2_input)C vram=$(tC temp3_input)C"; done
	stop_load; t=0
	while [ $t -lt 240 ]; do sleep 3; t=$((t+3)); log "   cool t+${t}s fan1=$(fan) pkg=$(tC temp2_input)C vram=$(tC temp3_input)C"; done
	"$XF" auto >>"$LOG" 2>&1; watch 30 10
}
trap 'stop_load; cleanup' EXIT INT TERM
if [ $# -eq 0 ]; then set -- q15; fi
for q in "$@"; do "$q"; done
log "ALL DONE"
