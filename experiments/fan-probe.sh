#!/bin/sh
# SPDX-License-Identifier: MIT
# fan-probe.sh — send candidate FAN_SPEED_CONTROL (0x7D) payloads to a DG2 and
# watch the tach after each. Root. Logs to stdout. Reverts with "commit 0".
T=$(dirname "$0")/xe-fan
H=$(ls -d /sys/class/drm/card*/device/hwmon/hwmon* | head -1)
watch() { # label
  echo "== $1"
  for i in 1 2 3 4 5; do
    sleep 2
    echo "   t+$((i*2))s fan1=$(cat $H/fan1_input) fan2=$(cat $H/fan2_input) pkg=$(cat $H/temp2_input) vram=$(cat $H/temp3_input)"
  done
}
cat $H/fan1_input >/dev/null
watch "baseline"
$T raw 0x7d 0 0 100;            watch "p1=0 p2=0 d0=100"
$T raw 0x7d 0 0 0x6400;         watch "p1=0 p2=0 d0=0x6400"
$T raw 0x7d 1 0 0x6400; $T raw 0x7d 0 0 1;  watch "BMG seq fan0: point(0C,100%) + commit 1"
$T raw 0x7d 1 1 0x6400; $T raw 0x7d 0 1 1;  watch "BMG seq fan1: point(0C,100%) + commit 1"
$T raw 0x7d 0 0 0; $T raw 0x7d 0 1 0;       watch "revert: commit 0 on both fans"
$T raw 0x7d 0 0 0x64; $T raw 0x7d 0 0 0xff; $T raw 0x7d 0 0 0xff00; watch "d0=0x64,0xff,0xff00"
$T raw 0x7d 0 0 0 0x64; $T raw 0x7d 0 0 0 0x6400; watch "d1=0x64 then d1=0x6400"
$T raw 0x7d 0 0 0 0; watch "final d0=d1=0"
echo "done"
