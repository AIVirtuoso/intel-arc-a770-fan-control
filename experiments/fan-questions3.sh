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
LOG=$D/../evidence/fan-questions3-$STAMP.log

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

log "== fan-questions3 $STAMP card=$CARD hwmon=$H"; samp 0
# q14 — model test. Model from batches 1-2: (1) a table whose temps or speeds
# decrease is rejected silently (status 0) and the previous table stays;
# (2) the temperature axis works only with >= 3 points because the last
# point is a sentinel whose speed is never used; (3) count N re-arms the
# previous table before pairs arrive. A 40 % marker table precedes each step
# so "rejected" reads as ~1573 rpm.
marker() { "$XF" curve "0:40,110:40" >>"$LOG" 2>&1; log "-- marker 0:40,110:40"; stats 40 5; }
q14() {
	log "#### Q14 model test (marker 40 % = ~1573 rpm; 30 % ~1100-1400; 60 % ~2430; 100 % ~3520)"
	marker; log "-- a: 0:100,1:30 (decreasing speed) -> rejected => stays 40 %"; curve "0:100,1:30"; stats 60 5
	marker; log "-- b: 0:30,0:100 (equal temps)"; curve "0:30,0:100"; stats 60 5
	marker; log "-- c: 0:30,40:60,110:100 -> 60 % if reading >= 40"; curve "0:30,40:60,110:100"; stats 75 5
	marker; log "-- d: 0:30,60:60,110:100 -> 30 % if reading < 60"; curve "0:30,60:60,110:100"; stats 75 5
	marker; log "-- e: 0:30,40:60,45:100 -> 60 % if last point is a sentinel, 100 % if reading >= 45 selects it"; curve "0:30,40:60,45:100"; stats 75 5
	marker; log "-- f: 0:30,1:60,110:100 (count 3, step at 1 C) -> 60 %"; curve "0:30,1:60,110:100"; stats 75 5
	log "#### Q14f sensor sweep: 0:30,T:60,110:100 — flips 60 -> 30 where T passes the firmware's reading"
	for T in 34 38 42 46 50 54 58 62; do curve "0:30,$T:60,110:100"; stats 60 5; done
	marker; log "-- g: count 1 + (0:100) -> stock (0 rpm with bursts) if the single point is a sentinel"; raw 1 0 1; raw 2 0 0x00006400; stats 75 5
	marker; log "-- h: [Q9g replay] auto 40 s, then count 2 + pair (0:100,40:30) -> 40 % if count re-arms the marker and the pair is rejected"
	"$XF" auto >>"$LOG" 2>&1; sleep 40; samp 40; raw 1 0 2; raw 2 0 0x1e286400; stats 60 5
	marker; log "-- i: [Q9a replay] auto 40 s, then pair only (0:100,110:100) without count"
	"$XF" auto >>"$LOG" 2>&1; sleep 40; samp 40; raw 2 0 0x646e6400; stats 60 5
	log "-- j: then count 2 -> 100 % if the pair was stored and count arms it"; raw 1 0 2; stats 60 5
	"$XF" auto >>"$LOG" 2>&1; watch 30 10
}
if [ $# -eq 0 ]; then set -- q14; fi
for q in "$@"; do "$q"; done
log "ALL DONE"
