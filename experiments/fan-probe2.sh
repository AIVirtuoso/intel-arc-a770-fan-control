#!/bin/sh
# SPDX-License-Identifier: MIT
# fan-probe2.sh — DG2 (Windows-driver, pre-0x4fa platform) fan table protocol:
#   0x7D sub 1, data0 = point count (<=10)
#   0x7D sub 2, data0 = pt[i] | pt[i+1]<<16, pt = tempC | speed%<<8, repeated
T=$(dirname "$0")/xe-fan
H=$(ls -d /sys/class/drm/card*/device/hwmon/hwmon* | head -1)
watch() { echo "== $1"; for i in 1 2 3 4 5 6 7 8; do sleep 2; echo "   t+$((i*2))s fan1=$(cat $H/fan1_input) fan2=$(cat $H/fan2_input) pkg=$(cat $H/temp2_input) vram=$(cat $H/temp3_input)"; done; }
cat $H/fan1_input >/dev/null
watch "baseline"
$T raw 0x7d 1 0 2; $T raw 0x7d 2 0 0x6464641e;  watch "table: (30C,100%) (100C,100%)"
$T raw 0x7d 1 0 2; $T raw 0x7d 2 0 0x6464281e;  watch "table: (30C,40%) (100C,100%)"
$T raw 0x7d 1 0 0;                              watch "count 0 (revert attempt)"
$T raw 0x7d 1 0 3; $T raw 0x7d 2 0 0x1e461437; $T raw 0x7d 2 0 0x00006464; watch "table: (55C,20%) (70C,30%) (100C,100%) (3 points, odd)"
echo done
