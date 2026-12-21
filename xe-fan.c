// SPDX-License-Identifier: MIT
// xe-fan — user fan curves for Intel Arc under i915 or xe, from userspace,
// by speaking the PCODE FAN_SPEED_CONTROL mailbox (0x7D) through BAR0.
//
// Two protocols share that command. The firmware picks one by platform and
// silently ignores the other (status 0, data 0, no fan change):
//
//   DG2 / Alchemist (A380..A770). Recovered from the Windows kernel driver
//   (igdkmdn64.sys 32.0.101.8509 takes this branch for every platform older
//   than Battlemage) and verified on an A770 against the card's own tach,
//   2026-09-01/02. param2 is always 0:
//     sub 0x1  data0 = number of points (1..10); 0 hands control back to
//                      the firmware's stock curve
//     sub 0x2  data0 = pt[i] | pt[i+1] << 16, pt = tempC | speed% << 8,
//                      one call per pair, in table order (high half 0 if odd)
//   Firmware semantics, measured: the LAST point is a sentinel whose speed is
//   never used; between the others it interpolates linearly on the package
//   temperature (hwmon temp2) and holds the last usable speed above them; it
//   validates nothing, has no read-back and applies no safety floor of its
//   own (30 % flat under 160 W stayed at 30 %). `curve` appends the sentinel.
//   The table lives in pUnit RAM: it survives the card's runtime suspend
//   (D3hot), s2idle and a driver unbind/rebind, but not S3 or a reboot, so it
//   has to be re-sent after those (see nix/xe-fan.nix for a systemd shape).
//
//   Battlemage. Intel's "drm/xe/hwmon: expose fan control" series
//   (patchwork.freedesktop.org series 168027; not in mainline as of 7.2),
//   kept here as the bmg-* commands. Inert on DG2; untested on BMG hardware.
//     mailbox 0x7D, param1 = subcommand, param2 = fan index
//     0x0 WRITE_NUM_FAN_CONTROL_POINTS  data0 = N (commit user table; 0 = stock)
//     0x1 WRITE_FAN_TABLE               data0 = temp | speed% << 8, sequential
//     0x3 READ_MAX_FAN_RPS              -> data0
//     0x4 READ_NUM_FANS                 -> data0 (mask; 0 on DG2)
//     0x5 READ_STOCK_FAN_CONTROL_POINTS -> data0
//     0x6 READ_USER_FAN_CONTROL_POINTS  -> data0
//     0x7 READ_FAN_TABLE                data0 = type<<31 | point -> temp|speed<<8
//     0x8 READ_FAN_MIN_PWM              -> data0
//
// Registers (tile 0 MMIO, BAR0): PCODE_MAILBOX 0x138124, DATA0 0x138128,
// DATA1 0x13812C. Bit 31 of MAILBOX is READY (busy while set); low byte is
// the completion status.
//
// Caveats, deliberately:
//  * The kernel's pcode mutex cannot be taken from here. The driver touches
//    the mailbox rarely at idle (cdclk changes on modeset), so we check READY
//    before every exchange and retry on contention.
//  * The card must be in D0. We pin it via power/control=on and restore.
//  * Must run as root (BAR0 mmap via sysfs). Refuses to talk to a mailbox
//    that reads 0xffffffff (card off the bus).
//
// Written with an AI coding assistant (Claude Code) and tested on hardware.
// Read it before running it as root. Kernel-side reuse: see
// Documentation/process/coding-assistants.rst (Assisted-by: LLM, human DCO).
//
// Build:  gcc -O2 -Wall -o xe-fan xe-fan.c
// Usage:  see usage() below.

#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define PCODE_MAILBOX 0x138124u
#define PCODE_DATA0   0x138128u
#define PCODE_DATA1   0x13812Cu
#define PCODE_READY   (1u << 31)
#define MBOX(cmd, p1, p2) ((uint32_t)(cmd) | ((uint32_t)(p1) << 8) | ((uint32_t)(p2) << 16))

#define FAN_SPEED_CONTROL 0x7D
#define FSC_WRITE_NUM_POINTS 0x0
#define FSC_WRITE_FAN_TABLE  0x1
#define FSC_READ_MAX_FAN_RPS 0x3
#define FSC_READ_NUM_FANS    0x4
#define FSC_READ_STOCK_COUNT 0x5
#define FSC_READ_USER_COUNT  0x6
#define FSC_READ_FAN_TABLE   0x7
#define FSC_READ_MIN_PWM     0x8
#define STOCK_TABLE 0u
#define USER_TABLE  1u
#define FCP_INDEX(type, pt) (((uint32_t)(type) << 31) | ((uint32_t)(pt) & 0x7fffffffu))
#define MAX_POINTS 10
#define MAP_LEN 0x200000u
#define SYSFS_ROOT_DEFAULT "/sys"
#define PCI_RESOURCE_MEM 0x00000200ULL

static const uint16_t dg2_device_ids[] = {
	0x56a0, 0x56a6,
};

static const char *pcode_err(uint32_t e) {
	switch (e) {
	case 0x0: return "ok";
	case 0x1: return "illegal command";
	case 0x2: return "timeout";
	case 0x3: return "illegal data";
	case 0x4: return "illegal subcommand";
	case 0x6: return "pcode locked";
	case 0x10: return "GT ratio out of range";
	case 0x11: return "rejected";
	default: return "unknown";
	}
}

static char bdf[32];
static char pmctl_path[256];
static char pmctl_saved[16];
static char sysfs_root[256] = SYSFS_ROOT_DEFAULT;
static volatile uint32_t *mmio;
static int verbose;

static void die(const char *fmt, ...) {
	va_list ap; va_start(ap, fmt); vfprintf(stderr, fmt, ap); va_end(ap);
	fputc('\n', stderr);
	exit(1);
}

static void copy_string(char *dst, size_t n, const char *src, const char *what) {
	size_t len = strlen(src);
	if (len >= n) die("%s is too long", what);
	memcpy(dst, src, len + 1);
}

static int read_str(const char *path, char *buf, size_t n) {
	FILE *f = fopen(path, "r");
	if (!f) return -1;
	if (!fgets(buf, n, f)) { fclose(f); return -1; }
	fclose(f);
	buf[strcspn(buf, "\n")] = 0;
	return 0;
}

static int write_str(const char *path, const char *s) {
	FILE *f = fopen(path, "w");
	if (!f) return -1;
	int r = fputs(s, f) < 0 ? -1 : 0;
	if (fclose(f)) r = -1;
	return r;
}

static int valid_bdf(const char *s) {
	if (strlen(s) != 12 || s[4] != ':' || s[7] != ':' || s[10] != '.')
		return 0;
	for (int i = 0; i < 12; i++) {
		if (i == 4 || i == 7 || i == 10) continue;
		if (i == 11) {
			if (s[i] < '0' || s[i] > '7') return 0;
		} else if (!((s[i] >= '0' && s[i] <= '9') ||
			     (s[i] >= 'a' && s[i] <= 'f') ||
			     (s[i] >= 'A' && s[i] <= 'F'))) {
			return 0;
		}
	}
	return 1;
}

static int supported_device_id(const char *id) {
	char *end;
	unsigned long value = strtoul(id, &end, 16);
	if (*id == 0 || *end || value > UINT16_MAX) return 0;
	for (size_t i = 0; i < sizeof dg2_device_ids / sizeof dg2_device_ids[0]; i++)
		if (value == dg2_device_ids[i]) return 1;
	return 0;
}

static int read_link_name(const char *path, char *buf, size_t n) {
	ssize_t len = readlink(path, buf, n - 1);
	if (len < 0) return -1;
	buf[len] = 0;
	const char *slash = strrchr(buf, '/');
	if (slash) memmove(buf, slash + 1, strlen(slash + 1) + 1);
	return 0;
}

static void sysfs_path(char *out, size_t n, const char *relative) {
	int len = snprintf(out, n, "%s/%s", sysfs_root, relative);
	if (len < 0 || (size_t)len >= n) die("sysfs path is too long");
}

static int validate_device(const char *id, char *reason, size_t reason_len) {
	char p[512], value[64], driver[512];
	if (!valid_bdf(id)) {
		snprintf(reason, reason_len, "malformed BDF");
		return -1;
	}
	{
		char relative[128];
		snprintf(relative, sizeof relative, "bus/pci/devices/%s/vendor", id);
		sysfs_path(p, sizeof p, relative);
	}
	if (read_str(p, value, sizeof value) || strcmp(value, "0x8086")) {
		snprintf(reason, reason_len, "not an Intel PCI device");
		return -1;
	}
	{
		char relative[128];
		snprintf(relative, sizeof relative, "bus/pci/devices/%s/device", id);
		sysfs_path(p, sizeof p, relative);
	}
	if (read_str(p, value, sizeof value) || !supported_device_id(value)) {
		snprintf(reason, reason_len, "unsupported DG2 device ID");
		return -1;
	}
	{
		char relative[128];
		snprintf(relative, sizeof relative, "bus/pci/devices/%s/driver", id);
		sysfs_path(p, sizeof p, relative);
	}
	if (read_link_name(p, driver, sizeof driver) || (strcmp(driver, "xe") && strcmp(driver, "i915"))) {
		snprintf(reason, reason_len, "device is not bound to i915 or xe");
		return -1;
	}
	{
		char relative[128];
		snprintf(relative, sizeof relative, "bus/pci/devices/%s/resource", id);
		sysfs_path(p, sizeof p, relative);
	}
	FILE *f = fopen(p, "r");
	unsigned long long start, end, flags;
	if (!f || fscanf(f, "%llx %llx %llx", &start, &end, &flags) != 3) {
		if (f) fclose(f);
		snprintf(reason, reason_len, "cannot read BAR0 resource");
		return -1;
	}
	fclose(f);
	if (!start || end < start || !(flags & PCI_RESOURCE_MEM) ||
	    end - start + 1 < MAP_LEN) {
		snprintf(reason, reason_len, "BAR0 is not a readable memory BAR of at least %#x bytes", MAP_LEN);
		return -1;
	}
	return 0;
}

static void find_drm_device(void) {
	char drm_root[512];
	sysfs_path(drm_root, sizeof drm_root, "class/drm");
	DIR *d = opendir(drm_root);
	struct dirent *e;
	if (!d) die("opendir %s: %s", drm_root, strerror(errno));
	while ((e = readdir(d))) {
		char relative[512], p[512];
		if (strncmp(e->d_name, "card", 4) || strchr(e->d_name, '-')) continue;
		int len = snprintf(relative, sizeof relative, "class/drm/%s/device", e->d_name);
		if (len < 0 || (size_t)len >= sizeof relative) continue;
		sysfs_path(p, sizeof p, relative);
		char *real = realpath(p, NULL);
		if (!real) continue;
		const char *candidate = strrchr(real, '/') + 1;
		char reason[128];
		if (!validate_device(candidate, reason, sizeof reason)) {
			snprintf(bdf, sizeof bdf, "%s", candidate);
			free(real);
			closedir(d);
			return;
		}
		free(real);
	}
	closedir(d);
	die("no supported i915/xe-bound DG2 DRM device found");
}

static void device_path(char *out, size_t n, const char *suffix) {
	char relative[128];
	int len = snprintf(relative, sizeof relative, "bus/pci/devices/%s/%s", bdf, suffix);
	if (len < 0 || (size_t)len >= sizeof relative) die("device path is too long");
	sysfs_path(out, n, relative);
}

static void restore_pm(void) {
	if (pmctl_saved[0]) {
		write_str(pmctl_path, pmctl_saved);
		if (verbose) fprintf(stderr, "power/control restored to %s\n", pmctl_saved);
		pmctl_saved[0] = 0;
	}
}

static void on_signal(int sig) { restore_pm(); _exit(128 + sig); }

static void open_device(void) {
	char p[256];
	char reason[128];
	if (!bdf[0]) find_drm_device();
	if (validate_device(bdf, reason, sizeof reason))
		die("invalid device %s: %s", bdf, reason);
	device_path(pmctl_path, sizeof pmctl_path, "power/control");
	if (read_str(pmctl_path, pmctl_saved, sizeof pmctl_saved)) die("read %s: %s", pmctl_path, strerror(errno));
	if (strcmp(pmctl_saved, "on")) {
		if (write_str(pmctl_path, "on")) die("write on > %s: %s (need root)", pmctl_path, strerror(errno));
		atexit(restore_pm);
		signal(SIGINT, on_signal); signal(SIGTERM, on_signal); signal(SIGHUP, on_signal);
	} else {
		pmctl_saved[0] = 0; /* nothing to restore */
	}
	/* give runtime resume a moment, then confirm D0 */
	for (int i = 0; i < 100; i++) {
		char st[32];
		device_path(p, sizeof p, "power/runtime_status");
		if (!read_str(p, st, sizeof st) && !strcmp(st, "active")) break;
		usleep(10000);
	}
	device_path(p, sizeof p, "power/runtime_status");
	char runtime_status[32];
	if (read_str(p, runtime_status, sizeof runtime_status) || strcmp(runtime_status, "active"))
		die("device %s did not reach runtime-active D0 state", bdf);
	device_path(p, sizeof p, "resource0");
	int fd = open(p, O_RDWR | O_SYNC);
	if (fd < 0) die("open %s: %s (need root)", p, strerror(errno));
	mmio = mmap(NULL, MAP_LEN, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
	if (mmio == MAP_FAILED) die("mmap BAR0: %s (IO_STRICT_DEVMEM? region busy?)", strerror(errno));
	close(fd);
	uint32_t mb = mmio[PCODE_MAILBOX / 4];
	if (mb == 0xffffffffu) die("PCODE_MAILBOX reads 0xffffffff: card not in D0 or off the bus; aborting");
	if (verbose) fprintf(stderr, "%s: BAR0 mapped, PCODE_MAILBOX=0x%08x\n", bdf, mb);
}

/* returns 0 on success, -EAGAIN if busy, -ETIMEDOUT, or positive pcode error code */
static int mbox_rw(uint32_t mbox, uint32_t *d0, uint32_t *d1, int want_data) {
	if (mmio[PCODE_MAILBOX / 4] & PCODE_READY) return -EAGAIN;
	mmio[PCODE_DATA0 / 4] = *d0;
	mmio[PCODE_DATA1 / 4] = d1 ? *d1 : 0;
	mmio[PCODE_MAILBOX / 4] = PCODE_READY | mbox;
	struct timespec t0, t; clock_gettime(CLOCK_MONOTONIC, &t0);
	uint32_t mb;
	for (;;) {
		mb = mmio[PCODE_MAILBOX / 4];
		if (!(mb & PCODE_READY)) break;
		clock_gettime(CLOCK_MONOTONIC, &t);
		if ((t.tv_sec - t0.tv_sec) * 1000000L + (t.tv_nsec - t0.tv_nsec) / 1000 > 50000) return -ETIMEDOUT;
	}
	if (want_data) {
		*d0 = mmio[PCODE_DATA0 / 4];
		if (d1) *d1 = mmio[PCODE_DATA1 / 4];
	}
	return (int)(mb & 0xff);
}

static int pcode(uint32_t mbox, uint32_t *d0, uint32_t *d1, int want_data) {
	uint32_t in0 = *d0, in1 = d1 ? *d1 : 0;
	int r;
	for (int tries = 0; tries < 50; tries++) {
		*d0 = in0; if (d1) *d1 = in1;
		r = mbox_rw(mbox, d0, d1, want_data);
		if (r != -EAGAIN) break;
		usleep(1000);
	}
	if (verbose)
		fprintf(stderr, "  pcode mbox=0x%06x in=0x%08x out=0x%08x -> %d (%s)\n",
			mbox, in0, *d0, r, r < 0 ? strerror(-r) : pcode_err((uint32_t)r));
	return r;
}

static int fsc_read(int sub, int fan, uint32_t *val) {
	return pcode(MBOX(FAN_SPEED_CONTROL, sub, fan), val, NULL, 1);
}
static int fsc_write(int sub, int fan, uint32_t val) {
	return pcode(MBOX(FAN_SPEED_CONTROL, sub, fan), &val, NULL, 0);
}

static int read_table(int fan, unsigned type, int count, uint8_t temp[], uint8_t speed[]) {
	for (int i = 0; i < count; i++) {
		uint32_t v = FCP_INDEX(type, i);
		int r = fsc_read(FSC_READ_FAN_TABLE, fan, &v);
		if (r) return r;
		temp[i] = v & 0xff; speed[i] = (v >> 8) & 0xff;
	}
	return 0;
}

static void print_table(const char *name, int count, uint8_t temp[], uint8_t speed[]) {
	printf("  %-6s (%d points):", name, count);
	for (int i = 0; i < count; i++) printf(" %uC:%u%%", temp[i], speed[i]);
	printf("\n");
}

static int get_stock(int fan, int *count, uint8_t temp[], uint8_t speed[]) {
	uint32_t v = 0;
	int r = fsc_read(FSC_READ_STOCK_COUNT, fan, &v);
	if (r) return r;
	if (v > MAX_POINTS) { fprintf(stderr, "fan %d: stock count %u > %d, refusing\n", fan, v, MAX_POINTS); return -1; }
	*count = (int)v;
	return read_table(fan, STOCK_TABLE, *count, temp, speed);
}

static void hwmon_rpm(char *out, size_t n) {
	char p[1024], dir[512]; out[0] = 0;
	snprintf(dir, sizeof dir, "%s/bus/pci/devices/%s/hwmon", sysfs_root, bdf);
	DIR *d = opendir(dir); struct dirent *e;
	if (!d) return;
	while ((e = readdir(d))) {
		if (strncmp(e->d_name, "hwmon", 5)) continue;
		for (int i = 1; i <= 3; i++) {
			char v[32];
			snprintf(p, sizeof p, "%s/%s/fan%d_input", dir, e->d_name, i);
			if (read_str(p, v, sizeof v)) continue;
			size_t l = strlen(out);
			snprintf(out + l, n - l, "%sfan%d=%s rpm", l ? "  " : "", i, v);
		}
	}
	closedir(d);
}

static int cmd_info(int nfans) {
	uint32_t v;
	int r;
	v = 0; r = fsc_read(FSC_READ_NUM_FANS, 0, &v);
	printf("READ_NUM_FANS: %s (raw 0x%08x)%s\n", r ? pcode_err(r) : "ok", v,
	       r ? "" : "  [driver ignores this on DG2 and assumes 2]");
	for (int fan = 0; fan < nfans; fan++) {
		uint8_t t[MAX_POINTS], s[MAX_POINTS];
		int count;
		printf("fan %d:\n", fan);
		r = get_stock(fan, &count, t, s);
		if (r) printf("  stock table: error %d (%s)\n", r, r > 0 ? pcode_err(r) : strerror(-r));
		else print_table("stock", count, t, s);
		v = 0; r = fsc_read(FSC_READ_USER_COUNT, fan, &v);
		if (r) printf("  user table: error %d (%s)\n", r, r > 0 ? pcode_err(r) : strerror(-r));
		else if (v > MAX_POINTS) printf("  user table: count %u (invalid)\n", v);
		else if (v == 0) printf("  user   (0 points): not active, firmware uses stock table\n");
		else if (!read_table(fan, USER_TABLE, (int)v, t, s)) print_table("user", (int)v, t, s);
		v = 0; r = fsc_read(FSC_READ_MIN_PWM, fan, &v);
		printf("  min pwm: %s %u\n", r ? pcode_err(r) : "", v);
		v = 0; r = fsc_read(FSC_READ_MAX_FAN_RPS, fan, &v);
		printf("  max rps: %s %u (%u rpm)\n", r ? pcode_err(r) : "", v, v * 60);
	}
	char rpm[128]; hwmon_rpm(rpm, sizeof rpm);
	printf("hwmon: %s\n", rpm);
	return 0;
}

/* write a user table (temps/speeds strictly non-decreasing) and commit it */
static int commit_table(int fan, int count, const uint8_t temp[], const uint8_t speed[]) {
	for (int i = 1; i < count; i++)
		if (temp[i] < temp[i - 1] || speed[i] < speed[i - 1])
			die("fan %d: point %d (%uC:%u%%) below previous (%uC:%u%%); table must be non-decreasing",
			    fan, i, temp[i], speed[i], temp[i - 1], speed[i - 1]);
	for (int i = 0; i < count; i++) {
		int r = fsc_write(FSC_WRITE_FAN_TABLE, fan, (uint32_t)temp[i] | ((uint32_t)speed[i] << 8));
		if (r) { fprintf(stderr, "fan %d: write point %d failed: %s\n", fan, i, r > 0 ? pcode_err(r) : strerror(-r)); return r; }
	}
	int r = fsc_write(FSC_WRITE_NUM_POINTS, fan, (uint32_t)count);
	if (r) { fprintf(stderr, "fan %d: commit %d points failed: %s\n", fan, count, r > 0 ? pcode_err(r) : strerror(-r)); return r; }
	return 0;
}

static int cmd_set(int fan, int pct, int force) {
	uint8_t t[MAX_POINTS], s[MAX_POINTS];
	int count;
	uint32_t minpwm = 0;
	int r = get_stock(fan, &count, t, s);
	if (r) die("fan %d: cannot read stock table (%s); refusing to write", fan, r > 0 ? pcode_err(r) : strerror(-r));
	if (count == 0) die("fan %d: stock table has 0 points; refusing to write", fan);
	if (!fsc_read(FSC_READ_MIN_PWM, fan, &minpwm) && (int)minpwm > pct && !force) {
		fprintf(stderr, "fan %d: %d%% is below firmware min pwm %u, clamping (use --force to send anyway)\n", fan, pct, minpwm);
		pct = (int)minpwm;
	}
	if (pct > 100) pct = 100;
	for (int i = 0; i < count; i++) s[i] = (uint8_t)pct;   /* flat curve at stock temps */
	r = commit_table(fan, count, t, s);
	if (!r) printf("fan %d: user table committed, %d points at %d%%\n", fan, count, pct);
	return r;
}

static int cmd_curve(int fan, const char *spec) {
	uint8_t t[MAX_POINTS], s[MAX_POINTS];
	int count = 0;
	char *dup = strdup(spec), *tok, *save;
	for (tok = strtok_r(dup, ",", &save); tok; tok = strtok_r(NULL, ",", &save)) {
		unsigned a, b;
		if (sscanf(tok, "%u:%u", &a, &b) != 2 || a > 255 || b > 100) die("bad curve point '%s' (want TEMP:PCT)", tok);
		if (count >= MAX_POINTS) die("more than %d points", MAX_POINTS);
		t[count] = (uint8_t)a; s[count] = (uint8_t)b; count++;
	}
	free(dup);
	if (!count) die("empty curve");
	int r = commit_table(fan, count, t, s);
	if (!r) { printf("fan %d: ", fan); print_table("user", count, t, s); }
	return r;
}

static int cmd_auto(int fan) {
	int r = fsc_write(FSC_WRITE_NUM_POINTS, fan, 0);
	if (r) fprintf(stderr, "fan %d: revert to stock failed: %s\n", fan, r > 0 ? pcode_err(r) : strerror(-r));
	else printf("fan %d: user table disabled, stock curve active\n", fan);
	return r;
}

/* prove that MMIO writes land and the mailbox answers, using commands with known replies */
static int cmd_selftest(void) {
	uint32_t save = mmio[PCODE_DATA0 / 4], d0, d1;
	int bad = 0, r;
	mmio[PCODE_DATA0 / 4] = 0x5a5aa5a5u;
	d0 = mmio[PCODE_DATA0 / 4];
	printf("DATA0 scratch write/readback: wrote 0x5a5aa5a5 read 0x%08x -> %s\n", d0, d0 == 0x5a5aa5a5u ? "writes land" : "WRITES DO NOT LAND");
	if (d0 != 0x5a5aa5a5u) bad = 1;
	mmio[PCODE_DATA0 / 4] = save;
	d0 = 0; d1 = 0; r = pcode(MBOX(0x7E, 0x0, 0), &d0, &d1, 1);
	printf("DGFX_PCODE_STATUS/GET_INIT_STATUS: status %d (%s) data0=0x%08x (expect bit0=1) -> %s\n", r,
	       r < 0 ? strerror(-r) : pcode_err((uint32_t)r), d0, (r == 0 && (d0 & 1)) ? "mailbox answers" : "NO ANSWER");
	if (!(r == 0 && (d0 & 1))) bad = 1;
	d0 = 0; d1 = 0; r = pcode(MBOX(0x7C, 0x4, 0), &d0, &d1, 1);
	printf("POWER_SETUP/READ_I1: status %d (%s) data0=0x%08x data1=0x%08x\n", r, r < 0 ? strerror(-r) : pcode_err((uint32_t)r), d0, d1);
	d0 = 0; d1 = 0; r = pcode(MBOX(0x5C, 0x0, 0), &d0, &d1, 1);
	printf("LATE_BINDING/GET_CAPABILITY_STATUS: status %d (%s) data0=0x%08x\n", r, r < 0 ? strerror(-r) : pcode_err((uint32_t)r), d0);
	return bad;
}

/* ---- DG2 (Alchemist) protocol, as used by the Windows KMD for platforms older than BMG:
 *   0x7D sub 1, param2 0, data0 = point count (1..10); 0 hands control back to the stock curve
 *   0x7D sub 2, param2 0, data0 = pt[i] | pt[i+1] << 16, pt = tempC | speed% << 8, one call per pair
 * The firmware slews fan speed slowly (~50 rpm/s), so allow a minute for a new setpoint to settle.
 */
static int dg2_commit(int count, const uint8_t temp[], const uint8_t speed[]) {
	if (count < 0 || count > MAX_POINTS) die("point count must be 0..%d", MAX_POINTS);
	for (int i = 1; i < count; i++)
		if (temp[i] < temp[i - 1] || speed[i] < speed[i - 1])
			die("point %d (%uC:%u%%) below previous (%uC:%u%%); table must be non-decreasing", i, temp[i], speed[i], temp[i - 1], speed[i - 1]);
	int r = fsc_write(1, 0, (uint32_t)count);
	if (r) { fprintf(stderr, "sub1 count=%d failed: %s\n", count, r > 0 ? pcode_err(r) : strerror(-r)); return r; }
	for (int i = 0; i < count; i += 2) {
		uint32_t d = (uint32_t)temp[i] | ((uint32_t)speed[i] << 8);
		if (i + 1 < count) d |= ((uint32_t)temp[i + 1] | ((uint32_t)speed[i + 1] << 8)) << 16;
		r = fsc_write(2, 0, d);
		if (r) { fprintf(stderr, "sub2 pair %d failed: %s\n", i / 2, r > 0 ? pcode_err(r) : strerror(-r)); return r; }
	}
	return 0;
}

static int cmd_dg2_set(int pct) {
	uint8_t t[2] = {0, 110}, s[2] = {(uint8_t)pct, (uint8_t)pct};
	int r = dg2_commit(2, t, s);
	if (!r) printf("fan table committed: flat %d%% (0C..110C)\n", pct);
	return r;
}

/*
 * DG2 firmware semantics, measured 2026-09-01/02 (see the README, "What the
 * firmware does with the table"): the LAST point of the table is a sentinel whose speed is never
 * used; the firmware interpolates linearly between the remaining points on
 * the package temperature and holds the last usable speed above it. So a
 * user curve gets a sentinel appended here (same speed, higher temperature)
 * unless `raw` is given, in which case the table goes out exactly as typed.
 */
static int cmd_dg2_curve(const char *spec, int raw) {
	uint8_t t[MAX_POINTS], s[MAX_POINTS];
	int count = 0, limit = raw ? MAX_POINTS : MAX_POINTS - 1;
	char *dup = strdup(spec), *tok, *save;
	for (tok = strtok_r(dup, ",", &save); tok; tok = strtok_r(NULL, ",", &save)) {
		unsigned a, b;
		if (sscanf(tok, "%u:%u", &a, &b) != 2 || a > 255 || b > 100) die("bad curve point '%s' (want TEMP:PCT)", tok);
		if (count >= limit) die("more than %d points%s", limit, raw ? "" : " (the 10th is the sentinel)");
		t[count] = (uint8_t)a; s[count] = (uint8_t)b; count++;
	}
	free(dup);
	if (!count) die("empty curve");
	if (!raw) {
		t[count] = t[count - 1] < 250 ? (uint8_t)(t[count - 1] + 1) : 255;
		s[count] = s[count - 1];
		count++;
	}
	int r = dg2_commit(count, t, s);
	if (!r) print_table(raw ? "user (raw)" : "user (+sentinel)", count, t, s);
	return r;
}

static int cmd_dg2_auto(void) {
	int r = dg2_commit(0, NULL, NULL);
	if (!r) printf("user table cleared, firmware stock curve active\n");
	return r;
}

static void usage(void) {
	fprintf(stderr,
		"usage: xe-fan [-v] [-d BDF] [-n NFANS] [--sysfs-root PATH] COMMAND\n"
		"DG2 / Alchemist (verified on A770, this is the protocol the Windows driver uses):\n"
		"  set PCT                    flat curve: PCT%% at every temperature (0..100)\n"
		"  curve [raw] T:PCT,...      curve on the package temperature, linear between points,\n"
		"                             up to 9 points, non-decreasing; the firmware treats the\n"
		"                             LAST point as a sentinel it never uses, so one is appended\n"
		"                             for you unless 'raw' is given (then up to 10, sent as typed)\n"
		"  auto                       hand control back to the firmware stock curve\n"
		"Battlemage protocol (Intel series 168027; inert on DG2):\n"
		"  bmg-info                   read stock/user tables, min pwm, max rpm, current rpm\n"
		"  bmg-set FAN|all PCT [--force]  flat user curve: every stock point at PCT%%\n"
		"  bmg-curve FAN|all T:PCT,...  custom user curve (up to 10 points, non-decreasing)\n"
		"  bmg-auto [FAN|all]         drop the user table, firmware stock curve resumes\n"
		"Common:\n"
		"  rpm [SECONDS]              print hwmon fan speeds (after SECONDS of settling)\n"
		"  raw CMD SUB P2 [D0 [D1]]   one arbitrary mailbox exchange, prints data0/data1 back\n"
		"  selftest                   prove MMIO writes land and the mailbox answers\n"
		"  dump OFF LEN               hex dump of BAR0 registers (read-only)\n"
		"  watch OFF LEN SECS MS      log every register change in the window (read-only)\n"
		"FAN is 0-based. NFANS defaults to 2 (DG2). Needs root.\n");
	exit(2);
}

static int parse_fan(const char *s, int nfans, int *lo, int *hi) {
	if (!strcmp(s, "all")) { *lo = 0; *hi = nfans - 1; return 0; }
	char *end; long f = strtol(s, &end, 10);
	if (*end || f < 0 || f >= nfans) die("bad fan '%s' (0..%d or all)", s, nfans - 1);
	*lo = *hi = (int)f;
	return 0;
}

int main(int argc, char **argv) {
	int nfans = 2, i = 1;
	while (i < argc && argv[i][0] == '-') {
		if (!strcmp(argv[i], "-v")) verbose = 1;
		else if (!strcmp(argv[i], "-d") && i + 1 < argc)
			copy_string(bdf, sizeof bdf, argv[++i], "BDF");
		else if (!strcmp(argv[i], "-n") && i + 1 < argc) nfans = atoi(argv[++i]);
		else if (!strcmp(argv[i], "--sysfs-root") && i + 1 < argc)
			copy_string(sysfs_root, sizeof sysfs_root, argv[++i], "sysfs root");
		else usage();
		i++;
	}
	if (i >= argc) usage();
	const char *cmd = argv[i++];
	if (nfans < 1 || nfans > 3) die("NFANS must be 1..3");

	if (!strcmp(cmd, "rpm")) {
		char reason[128];
		if (!bdf[0]) find_drm_device();
		if (validate_device(bdf, reason, sizeof reason))
			die("invalid device %s: %s", bdf, reason);
		int secs = i < argc ? atoi(argv[i]) : 0;
		char rpm[128];
		hwmon_rpm(rpm, sizeof rpm);          /* primes the driver's delta */
		if (secs > 0) sleep(secs);
		hwmon_rpm(rpm, sizeof rpm);
		printf("%s\n", rpm);
		return 0;
	}

	open_device();
	int lo, hi, r = 0;
	if (!strcmp(cmd, "set")) {
		if (i >= argc) usage();
		int pct = atoi(argv[i]);
		if (pct < 0 || pct > 100) die("PCT must be 0..100");
		r = cmd_dg2_set(pct);
	} else if (!strcmp(cmd, "curve")) {
		int raw = 0;
		if (i < argc && !strcmp(argv[i], "raw")) { raw = 1; i++; }
		if (i >= argc) usage();
		r = cmd_dg2_curve(argv[i], raw);
	} else if (!strcmp(cmd, "auto")) {
		r = cmd_dg2_auto();
	} else if (!strcmp(cmd, "bmg-info")) {
		r = cmd_info(nfans);
	} else if (!strcmp(cmd, "bmg-set")) {
		if (i + 1 >= argc) usage();
		parse_fan(argv[i], nfans, &lo, &hi);
		int pct = atoi(argv[i + 1]);
		int force = i + 2 < argc && !strcmp(argv[i + 2], "--force");
		if (pct < 0 || pct > 100) die("PCT must be 0..100");
		for (int f = lo; f <= hi && !r; f++) r = cmd_set(f, pct, force);
	} else if (!strcmp(cmd, "bmg-curve")) {
		if (i + 1 >= argc) usage();
		parse_fan(argv[i], nfans, &lo, &hi);
		for (int f = lo; f <= hi && !r; f++) r = cmd_curve(f, argv[i + 1]);
	} else if (!strcmp(cmd, "bmg-auto")) {
		if (i < argc) parse_fan(argv[i], nfans, &lo, &hi); else { lo = 0; hi = nfans - 1; }
		for (int f = lo; f <= hi; f++) r |= cmd_auto(f);
	} else if (!strcmp(cmd, "raw")) {
		if (i + 2 >= argc) usage();
		uint32_t c = strtoul(argv[i], NULL, 0), sub = strtoul(argv[i + 1], NULL, 0), p2 = strtoul(argv[i + 2], NULL, 0);
		uint32_t d0 = i + 3 < argc ? (uint32_t)strtoul(argv[i + 3], NULL, 0) : 0;
		uint32_t d1 = i + 4 < argc ? (uint32_t)strtoul(argv[i + 4], NULL, 0) : 0;
		r = pcode(MBOX(c, sub, p2), &d0, &d1, 1);
		printf("mbox 0x%06x: status %d (%s) data0=0x%08x data1=0x%08x\n", MBOX(c, sub, p2), r,
		       r < 0 ? strerror(-r) : pcode_err((uint32_t)r), d0, d1);
	} else if (!strcmp(cmd, "dump")) {
		if (i + 1 >= argc) usage();
		uint32_t start = strtoul(argv[i], NULL, 0), len = strtoul(argv[i + 1], NULL, 0);
		if (start + len > MAP_LEN) die("range beyond mapped %#x", MAP_LEN);
		for (uint32_t off = start & ~0xfu; off < start + len; off += 16) {
			printf("%06x:", off);
			for (int k = 0; k < 4; k++) printf(" %08x", mmio[(off + 4 * k) / 4]);
			printf("\n");
		}
	} else if (!strcmp(cmd, "watch")) {
		/* watch OFF LEN SECS MS: print every register in [OFF,OFF+LEN) that changes, with fan rpm */
		if (i + 3 >= argc) usage();
		uint32_t start = strtoul(argv[i], NULL, 0) & ~3u, len = strtoul(argv[i + 1], NULL, 0);
		int secs = atoi(argv[i + 2]), ms = atoi(argv[i + 3]);
		if (start + len > MAP_LEN) die("range beyond mapped %#x", MAP_LEN);
		uint32_t n = len / 4, *prev = calloc(n, 4), *cnt = calloc(n, 4);
		for (uint32_t k = 0; k < n; k++) prev[k] = mmio[(start / 4) + k];
		struct timespec t0, t; clock_gettime(CLOCK_MONOTONIC, &t0);
		char rpm[128];
		for (;;) {
			usleep(ms * 1000);
			clock_gettime(CLOCK_MONOTONIC, &t);
			double el = (t.tv_sec - t0.tv_sec) + (t.tv_nsec - t0.tv_nsec) / 1e9;
			if (el > secs) break;
			hwmon_rpm(rpm, sizeof rpm);
			int hdr = 0;
			for (uint32_t k = 0; k < n; k++) {
				uint32_t v = mmio[(start / 4) + k];
				if (v == prev[k]) continue;
				cnt[k]++;
				if (!hdr) { printf("t=%6.1f %s\n", el, rpm); hdr = 1; }
				printf("    %06x: %08x -> %08x\n", start + 4 * k, prev[k], v);
				prev[k] = v;
			}
			fflush(stdout);
		}
		printf("change counts:\n");
		for (uint32_t k = 0; k < n; k++) if (cnt[k]) printf("    %06x: %u changes, last %08x\n", start + 4 * k, cnt[k], prev[k]);
	} else if (!strcmp(cmd, "selftest")) {
		r = cmd_selftest();
	} else usage();
	return r ? 1 : 0;
}
