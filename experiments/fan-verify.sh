#!/bin/sh
# SPDX-License-Identifier: MIT
# end-to-end check of the packaged commands: set 60 -> settle -> auto -> settle
T=$(dirname "$0")/xe-fan
H=$(ls -d /sys/class/drm/card*/device/hwmon/hwmon* | head -1)
watch() { echo "== $1"; n=$2; i=0; while [ $i -lt $n ]; do sleep 5; i=$((i+1)); echo "   t+$((i*5))s fan1=$(cat $H/fan1_input) fan2=$(cat $H/fan2_input) pkg=$(cat $H/temp2_input)"; done; }
cat $H/fan1_input >/dev/null
$T set 60;   watch "xe-fan set 60" 12
$T curve 40:30,60:50,80:80,90:100; watch "xe-fan curve 40:30,60:50,80:80,90:100 (pkg ~40C -> expect 30%)" 12
$T auto;     watch "xe-fan auto" 12
