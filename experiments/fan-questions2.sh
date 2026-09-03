#!/bin/sh
# SPDX-License-Identifier: MIT
# fan-questions2.sh — second batch, after fan-questions.sh showed that every
# non-flat curve yields point[0]'s speed. Root, xe only.
# Log: evidence/fan-questions2-<stamp>.log. Stock curve + display restored on exit.
#
#   usage: fan-questions2.sh [q12 q13 q1]      (default: all)
#
# q12  what is the temperature byte compared against? 2-point curves (0:30, T:100)
#      with T swept 1..250. A working comparison flips from 100 % to 30 % at the
#      T equal to the firmware's own reading, in its own units. Never flipping
#      means only point[0] is used (or the reading is 0).
# q13  order/position semantics: (0:100, 1:30), (0:30, 0:100), (0:100, 0:30),
#      3 points (0:30, 1:30, 2:100), and 4 points with the step in the 2nd pair.
# q1   runtime-suspend persistence retry. Refuses to run while nvtop (or any
#      other hwmon poller) keeps the card awake.
set -u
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
LOG=$D/../evidence/fan-questions2-$STAMP.log

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG"; }
tC() { echo $(( $(cat "$H/$1") / 1000 )); }
fan() { cat "$H/fan1_input"; }
samp() { log "   t+${1}s fan1=$(fan) pkg=$(tC temp2_input)C vram=$(tC temp3_input)C rs=$(cat "$DEV/power/runtime_status")"; }
watch() { n=$1; s=${2:-5}; t=0; while [ $t -lt "$n" ]; do sleep "$s"; t=$((t+s)); samp $t; done; }
# stats over N s; prints min/mean/max and the mean of the LAST half (settled)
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

log "== fan-questions2 $STAMP card=$CARD hwmon=$H"; samp 0

q12() {
	log "#### Q12 sweep second-point temperature: curve 0:30,T:100 — 100 % means reading < T"
	for T in 1 10 20 30 40 50 60 80 100 128 160 200 250; do
		curve "0:30,$T:100"; stats 60 5
	done
	log "#### Q12b same with the low speed first at high temp: curve 0:100,T:30 — 30 % means reading >= T"
	for T in 1 40 100 250; do
		curve "0:100,$T:30"; stats 60 5
	done
	"$XF" auto >>"$LOG" 2>&1; watch 30 10
}

q13() {
	log "#### Q13 position semantics"
	curve "0:30,0:100"; stats 60 5
	curve "0:100,0:30"; stats 60 5
	curve "0:30,1:30,2:100"; stats 60 5
	curve "0:30,1:30,2:100,3:100"; stats 60 5
	curve "0:100,1:100,2:30,3:30"; stats 60 5
	log "-- pair word swapped: high half first: (1:100 in low, 0:30 in high)"
	raw 1 0 2; raw 2 0 0x001e6401; stats 60 5
	"$XF" auto >>"$LOG" 2>&1; watch 30 10
}

q1() {
	log "#### Q1 (retry) survives runtime suspend?"
	for p in /proc/[0-9]*; do
		ls -l "$p"/fd 2>/dev/null | grep -q "/dev/dri" && log "   dri holder: $(basename "$p") $(cat "$p"/comm)"
	done
	if pgrep -x nvtop >/dev/null; then log "   nvtop is running: it polls hwmon and keeps the card awake; close it and rerun q1"; return; fi
	"$XF" set 50 >>"$LOG" 2>&1; stats 60 5
	display off
	t=0; susp=0; last=""
	while [ $t -lt 300 ]; do
		sleep 2; t=$((t+2)); rs=$(cat "$DEV/power/runtime_status")
		[ "$rs" != "$last" ] && { log "   t+${t}s runtime_status=$rs"; last=$rs; }
		if [ "$rs" = suspended ]; then susp=$((susp+2)); else susp=0; fi
		[ $susp -ge 90 ] && break
	done
	log "   suspended for ${susp}s (t=$t) usage=$(cat "$DEV/power/runtime_usage") -> first hwmon read"
	log "   FIRST READ fan1=$(fan) rs=$(cat "$DEV/power/runtime_status")"
	watch 90 5
	display on
	"$XF" auto >>"$LOG" 2>&1; watch 30 10
}

if [ $# -eq 0 ]; then set -- q12 q13 q1; fi
for q in "$@"; do "$q"; done
log "ALL DONE"
