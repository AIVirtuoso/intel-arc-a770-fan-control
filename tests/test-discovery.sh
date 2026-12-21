#!/bin/sh
set -eu

bin=${1:?usage: test-discovery.sh PATH-TO-XE-FAN}
root=$(mktemp -d "${TMPDIR:-/tmp}/xe-fan-test.XXXXXX")
trap 'rm -rf "$root"' EXIT HUP INT TERM

make_device() {
	bdf=$1
	driver=$2
	vendor=$3
	device=$4
	bar=$5
	dev=$root/bus/pci/devices/$bdf
	mkdir -p "$dev/power" "$dev/hwmon/hwmon7" \
		"$root/bus/pci/drivers/$driver"
	printf '%s\n' "$vendor" >"$dev/vendor"
	printf '%s\n' "$device" >"$dev/device"
	ln -s "$root/bus/pci/drivers/$driver" "$dev/driver"
	printf '%s\n' "$bar" >"$dev/resource"
	: >"$dev/resource0"
	printf 'on\n' >"$dev/power/control"
	printf 'active\n' >"$dev/power/runtime_status"
	printf '1234\n' >"$dev/hwmon/hwmon7/fan1_input"
}

expect_failure() {
	pattern=$1
	shift
	if output=$("$bin" --sysfs-root "$root" "$@" 2>&1); then
		echo "expected failure: $*" >&2
		exit 1
	fi
	echo "$output" | grep -F "$pattern" >/dev/null || {
		echo "missing '$pattern' in: $output" >&2
		exit 1
	}
}

good_bar='0x0000000010000000 0x00000000101fffff 0x0000000000000200'

mkdir -p "$root/class/drm"
make_device 0000:01:00.0 i915 0x8086 0x56a0 "$good_bar"
mkdir -p "$root/class/drm/card0"
ln -s "$root/bus/pci/devices/0000:01:00.0" "$root/class/drm/card0/device"
output=$("$bin" --sysfs-root "$root" rpm)
echo "$output" | grep -F 'fan1=1234 rpm' >/dev/null

make_device 0000:02:00.0 xe 0x8086 0x56a6 "$good_bar"
output=$("$bin" --sysfs-root "$root" -d 0000:02:00.0 rpm)
echo "$output" | grep -F 'fan1=1234 rpm' >/dev/null

expect_failure 'malformed BDF' -d ../not-a-bdf rpm

make_device 0000:03:00.0 i915 0x1002 0x56a0 "$good_bar"
expect_failure 'not an Intel PCI device' -d 0000:03:00.0 rpm

make_device 0000:04:00.0 i915 0x8086 0x1234 "$good_bar"
expect_failure 'unsupported DG2 device ID' -d 0000:04:00.0 rpm

make_device 0000:05:00.0 amdgpu 0x8086 0x56a0 "$good_bar"
expect_failure 'device is not bound to i915 or xe' -d 0000:05:00.0 rpm

make_device 0000:06:00.0 i915 0x8086 0x56a0 \
	'0x0000000010000000 0x00000000100fffff 0x0000000000000200'
expect_failure 'BAR0 is not a readable memory BAR' -d 0000:06:00.0 rpm

make_device 0000:07:00.0 i915 0x8086 0x56a0 "$good_bar"
printf 'suspended\n' >"$root/bus/pci/devices/0000:07:00.0/power/runtime_status"
printf 'auto\n' >"$root/bus/pci/devices/0000:07:00.0/power/control"
expect_failure 'did not reach runtime-active D0 state' \
	-d 0000:07:00.0 selftest

unlink "$root/class/drm/card0/device"
ln -s "$root/bus/pci/devices/0000:03:00.0" "$root/class/drm/card0/device"
expect_failure 'no supported i915/xe-bound DG2 DRM device found' rpm
mkdir -p "$root/class/drm/card1"
ln -s "$root/bus/pci/devices/0000:02:00.0" "$root/class/drm/card1/device"
output=$("$bin" --sysfs-root "$root" rpm)
echo "$output" | grep -F 'fan1=1234 rpm' >/dev/null

echo "device discovery tests passed"
