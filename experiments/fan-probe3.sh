#!/bin/sh
# SPDX-License-Identifier: MIT
T=$(dirname "$0")/xe-fan
H=$(ls -d /sys/class/drm/card*/device/hwmon/hwmon* | head -1)
watch() { echo "== $1"; n=$2; i=0; while [ $i -lt $n ]; do sleep 3; i=$((i+1)); echo "   t+$((i*3))s fan1=$(cat $H/fan1_input) fan2=$(cat $H/fan2_input) pkg=$(cat $H/temp2_input)"; done; }
cat $H/fan1_input >/dev/null
watch "settling after previous tables" 15
$T raw 0x7d 1 0 2; $T raw 0x7d 2 0 0x6464321e;  watch "table: (30C,50%) (100C,100%) -> expect steady mid rpm" 30
$T raw 0x7d 1 0 0;                              watch "count 0 -> expect stock idle behaviour (0 rpm + bursts)" 30
echo done
