#!/bin/sh
# SPDX-License-Identifier: MIT
# fan-questions.sh — answer the open DG2 fan-control questions in one sitting.
# Root, xe only. Log: evidence/fan-questions-<stamp>.log. Restores the stock
# curve and the display on every exit path.
#
#   usage: fan-questions.sh [q7 q4 q5 q9 q10 q1 q5b q6 q8]   (default: all, in that order)
#
# q7   rpm-vs-percent map and lowest stable setpoint
# q4   which temperature sensor drives the curve
# q5   interpolation vs step between points
# q9   protocol semantics: pairs without count, count without pairs, invalid input
# q10  param2 = 1 (per-fan table?)
# q1   does the table survive the card's runtime suspend (display off -> D3hot)
# q5b  hysteresis around a sharp step, under gpuload
# q6   does firmware override a low flat curve under load (watchdog at 85/90 C)
# q8   30 min hold at 50 % in D0 — does the table age out
#
# Uses SCROLLSOCK (default: the running scroll session's IPC socket) for q1.

set -u
PATH=/run/wrappers/bin:/run/current-system/sw/bin:$PATH
D=$(cd "$(dirname "$0")" && pwd)
XF=$D/../xe-fan
GL=$D/gpuload
USER_NAME=${SUDO_USER:-$(logname 2>/dev/null || id -un)}
CARD=""
for c in /sys/class/drm/card*; do
	[ "$(basename "$(readlink -f "$c/device/driver" 2>/dev/null)")" = xe ] && [ -d "$c/device/hwmon" ] && { CARD=$c; break; }
done
[ -n "$CARD" ] || { echo "no xe card"; exit 1; }
DEV=$CARD/device
H=$(ls -d "$DEV"/hwmon/hwmon* | head -1)
FREQ=$(ls -d "$DEV"/tile0/gt0/freq0 2>/dev/null | head -1)
SOCK=${SCROLLSOCK:-$(ls /run/user/1000/scroll-ipc.*.sock 2>/dev/null | head -1)}
STAMP=$(date +%Y%m%d-%H%M%S)
LOG=$D/../evidence/fan-questions-$STAMP.log
GLPID=""

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$LOG"; }
tC() { echo $(( $(cat "$H/$1") / 1000 )); }          # temp in C
fan() { cat "$H/fan1_input"; }
# sample line: touches hwmon (resumes the card) — never use while probing suspend
samp() { log "   t+${1}s fan1=$(fan) pkg=$(tC temp2_input)C vram=$(tC temp3_input)C rs=$(cat "$DEV/power/runtime_status") freq=$(cat "$FREQ/act_freq" 2>/dev/null)"; }
# watch N seconds, sample every S seconds
watch() { n=$1; s=${2:-5}; t=0; while [ $t -lt "$n" ]; do sleep "$s"; t=$((t+s)); samp $t; done; }
# stats over N seconds: prints min/mean/max of fan1
stats() { n=$1; s=${2:-5}; t=0; min=999999; max=0; sum=0; k=0
	while [ $t -lt "$n" ]; do sleep "$s"; t=$((t+s)); f=$(fan); sum=$((sum+f)); k=$((k+1))
		[ "$f" -lt $min ] && min=$f; [ "$f" -gt $max ] && max=$f
		log "   t+${t}s fan1=$f pkg=$(tC temp2_input)C vram=$(tC temp3_input)C"; done
	log "   STATS min=$min mean=$((sum/k)) max=$max"; }
display() { [ -n "$SOCK" ] && scrollmsg -s "$SOCK" "output * power $1" >/dev/null 2>&1; log "display power $1"; }
stop_load() { [ -n "$GLPID" ] && { kill "$GLPID" 2>/dev/null; wait "$GLPID" 2>/dev/null; GLPID=""; log "gpuload stopped"; }; }
start_load() { runuser -u "$USER_NAME" -- env OCL_ICD_VENDORS=/run/opengl-driver/etc/OpenCL/vendors "$GL" "$1" >>"$LOG" 2>&1 & GLPID=$!; log "gpuload $1 s started pid $GLPID"; }
cleanup() { stop_load; display on; "$XF" auto >>"$LOG" 2>&1; log "cleanup: stock curve restored"; }
trap cleanup EXIT INT TERM

log "== fan-questions $STAMP card=$CARD hwmon=$H sock=$SOCK"
log "== baseline"; samp 0
"$XF" selftest >>"$LOG" 2>&1 || { log "selftest failed"; exit 1; }

q7() {
	log "#### Q7 rpm vs percent, 90 s per step"
	for p in 20 25 30 35 40 50 60 70 80 90 100; do
		log "-- set $p"; "$XF" set "$p" >>"$LOG" 2>&1; stats 90 5
	done
	"$XF" auto >>"$LOG" 2>&1; log "-- auto"; watch 60 10
}

q4() {
	log "#### Q4 which sensor drives the curve"
	t2=$(tC temp2_input); t3=$(tC temp3_input)
	if [ $((t3 - t2)) -lt 3 ]; then log "gap pkg=$t2 vram=$t3 < 3 C, cannot discriminate; skipping"; return; fi
	a=$((t2 + 1)); b=$((t3 - 1))
	log "pkg=$t2 vram=$t3 -> curve $a:30,$b:100  (pkg below first point -> ~30 %; vram above last -> 100 %)"
	"$XF" curve "$a:30,$b:100" >>"$LOG" 2>&1; stats 90 5
	log "Q4 reading: ~30 % rpm => package sensor; 100 % => VRAM/board sensor; between => interpolation on a sensor between them"
	"$XF" auto >>"$LOG" 2>&1; watch 30 10
}

q5() {
	log "#### Q5 interpolation vs step"
	t2=$(tC temp2_input); a=$((t2 - 10)); b=$((t2 + 10))
	log "pkg=$t2 -> curve $a:30,$b:100 (linear => 65 % at $t2 C)"
	"$XF" curve "$a:30,$b:100" >>"$LOG" 2>&1; stats 90 5
	"$XF" auto >>"$LOG" 2>&1; watch 30 10
}

raw() { log "raw 0x7d $*"; "$XF" raw 0x7d "$@" 2>&1 | tee -a "$LOG"; }
q9() {
	log "#### Q9 protocol semantics (each step from stock)"
	"$XF" auto >>"$LOG" 2>&1
	log "-- 9a: pair (0C:100,110C:100) with NO count first"
	raw 2 0 0x646e6400; stats 45 5
	log "-- 9b: count=2 alone (after 9a's pair)"
	raw 1 0 2; stats 45 5
	log "-- 9c: now the pair at 50 % (0C:50,110C:50)"
	raw 2 0 0x326e3200; stats 45 5
	"$XF" auto >>"$LOG" 2>&1; log "-- auto"; watch 30 10
	log "-- 9d: count=11"
	raw 1 0 11; raw 1 0 0
	log "-- 9e: speed 150 %: count 2, pair (0C:150,110C:150)"
	raw 1 0 2; raw 2 0 0x966e9600; stats 45 5
	"$XF" auto >>"$LOG" 2>&1; watch 30 10
	log "-- 9f: temp 200 C: count 2, pair (0C:100,200C:100)"
	raw 1 0 2; raw 2 0 0x64c86400; stats 45 5
	"$XF" auto >>"$LOG" 2>&1; watch 30 10
	log "-- 9g: decreasing temps: count 2, pair (60C:100,40C:30)"
	raw 1 0 2; raw 2 0 0x1e286400; stats 45 5
	"$XF" auto >>"$LOG" 2>&1; watch 30 10
	log "-- 9h: count 1, single point (0C:100) in low half only"
	raw 1 0 1; raw 2 0 0x00006400; stats 45 5
	"$XF" auto >>"$LOG" 2>&1; watch 30 10
}

q10() {
	log "#### Q10 param2 = 1: count 2 + pair (0C:100,110C:100) with fan index 1"
	raw 1 1 2; raw 2 1 0x646e6400; stats 60 5
	raw 1 1 0; "$XF" auto >>"$LOG" 2>&1; watch 30 10
}

q1() {
	log "#### Q1 survives runtime suspend? set 50, display off, wait for D3hot"
	"$XF" set 50 >>"$LOG" 2>&1; stats 60 5
	display off
	# no device access from here: poll only runtime_status
	t=0; susp=0; last=""
	while [ $t -lt 300 ]; do
		sleep 2; t=$((t+2)); rs=$(cat "$DEV/power/runtime_status")
		[ "$rs" != "$last" ] && { log "   t+${t}s runtime_status=$rs"; last=$rs; }
		if [ "$rs" = suspended ]; then susp=$((susp+2)); else susp=0; fi
		[ $susp -ge 90 ] && break
	done
	log "   suspended for ${susp}s (t=$t) -> first hwmon read (resumes the card)"
	f=$(fan); log "   FIRST READ fan1=$f rs=$(cat "$DEV/power/runtime_status")"
	log "   ~2100 at once => table kept, fan ran through D3hot | 0 then ramp => kept, fan parked | 0 stays => lost on runtime resume"
	watch 90 5
	display on
	"$XF" auto >>"$LOG" 2>&1; watch 30 10
}

q5b() {
	log "#### Q5b hysteresis: sharp step under load"
	t2=$(tC temp2_input); a=$((t2 + 6)); b=$((t2 + 7))
	log "pkg=$t2 -> curve $a:30,$b:100; load until fan > 3000, then cool"
	"$XF" curve "$a:30,$b:100" >>"$LOG" 2>&1
	start_load 400; t=0; up=""
	while [ $t -lt 400 ]; do sleep 2; t=$((t+2)); f=$(fan); p=$(tC temp2_input)
		log "   load t+${t}s fan1=$f pkg=${p}C vram=$(tC temp3_input)C"
		[ -z "$up" ] && [ "$f" -gt 3000 ] && up=$t
		[ -n "$up" ] && [ $((t - up)) -ge 30 ] && break
		[ "$p" -ge 85 ] && { log "ABORT pkg $p C"; break; }
	done
	stop_load; t=0
	while [ $t -lt 300 ]; do sleep 2; t=$((t+2)); f=$(fan)
		log "   cool t+${t}s fan1=$f pkg=$(tC temp2_input)C vram=$(tC temp3_input)C"
		[ "$f" -lt 2000 ] && [ $t -gt 20 ] && break
	done
	"$XF" auto >>"$LOG" 2>&1; watch 30 10
}

q6() {
	log "#### Q6 firmware override under load with a flat 30 % table (watchdog pkg>=85 or vram>=90)"
	"$XF" set 30 >>"$LOG" 2>&1; stats 45 5
	start_load 300; t=0
	while [ $t -lt 300 ]; do sleep 2; t=$((t+2)); f=$(fan); p=$(tC temp2_input); v=$(tC temp3_input)
		log "   load t+${t}s fan1=$f pkg=${p}C vram=${v}C freq=$(cat "$FREQ/act_freq" 2>/dev/null)"
		[ "$p" -ge 85 ] || [ "$v" -ge 90 ] && { log "ABORT pkg=$p vram=$v"; break; }
	done
	stop_load
	log "Q6 reading: fan1 rising well above the 30 % level while the table is flat => firmware safety floor"
	"$XF" auto >>"$LOG" 2>&1; watch 90 10
}

q8() {
	log "#### Q8 30 min hold at 50 % with the card awake"
	echo on > "$DEV/power/control"
	"$XF" set 50 >>"$LOG" 2>&1; stats 1800 30
	echo auto > "$DEV/power/control"
	"$XF" auto >>"$LOG" 2>&1; watch 30 10
}

if [ $# -eq 0 ]; then set -- q7 q4 q5 q9 q10 q1 q5b q6 q8; fi
for q in "$@"; do "$q"; done
log "ALL DONE"
