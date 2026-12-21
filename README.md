# Fan control for the Intel Arc A770 (Alchemist / DG2) on Linux

The `xe` driver reports fan speed for DG2 cards (`fan1_input`) but offers no
way to set it, and Intel's pending "expose fan control" series (patchwork
168027) speaks the Battlemage mailbox protocol, which DG2 firmware silently
ignores. This repository documents the encoding DG2 actually accepts, found in
the Windows driver and verified on an A770 against the card's own tach, and
ships a tool that uses it plus a NixOS unit that keeps the curve across
reboot and suspend.

```
gcc -O2 -Wall -o xe-fan xe-fan.c
sudo ./xe-fan curve 0:35,55:35,70:55,85:80,95:100
sudo ./xe-fan rpm 60
```

Verified on a Sparkle Arc A770 Titan OC (`8086:56a0`, subsystem `172f:3937`),
GSC firmware DG02_1.3266, kernel 7.2.2, `xe` driver. The explicit-BDF path has also been exercised on a Sparkle Arc A310 ECO
(`8086:56a6`, subsystem `172f:4019`) under `i915`. Auto-discovery supports the
`xe` and `i915` drivers for the explicitly allowlisted A770 (`56a0`) and A310
(`56a6`) PCI IDs. Reports from other cards are welcome as issues, but the tool
will reject other PCI IDs until they are explicitly added.

## Commands

| command | effect |
|---|---|
| `set PCT` | flat curve, PCT % at every temperature |
| `curve T:PCT,...` | up to 9 points, non-decreasing in both, evaluated on the package temperature; the sentinel point the firmware needs is appended for you |
| `curve raw T:PCT,...` | up to 10 points, sent exactly as typed |
| `auto` | hand control back to the firmware's stock curve |
| `rpm [SECONDS]` | print hwmon fan speeds after SECONDS of settling |
| `selftest` | prove that MMIO writes land and pcode answers |
| `raw CMD SUB P2 [D0 [D1]]` | one arbitrary mailbox exchange |
| `dump OFF LEN`, `watch OFF LEN SECS MS` | read-only BAR0 inspection |
| `bmg-info`, `bmg-set`, `bmg-curve`, `bmg-auto` | the Battlemage protocol of series 168027; inert on DG2, untested on Battlemage |

Options: `-v` verbose, `-d BDF` to pick a card (default: the first
allowlisted DG2 DRM device bound to `i915` or `xe`), `-n NFANS` for the
`bmg-*` commands. Root is required. Before MMIO, the tool validates that the
selected PCI device is an allowlisted DG2 card on an expected driver and has a
sufficiently large memory BAR, then waits for runtime D0.

## What the firmware does with the table

All of this was measured; the logs are in `evidence/`.

- The last point of the table is a sentinel whose speed is never used.
  `curve` appends one. With `curve raw`, add it yourself.
- Between the other points the firmware interpolates linearly on the package
  temperature (`temp2`, not the VRAM sensor) and holds the last usable speed
  above them. There is no dead band; the only dynamics is a slew of about
  50 rpm/s, so allow a minute for a new table to settle.
- There is no safety floor. A flat 30 % table under 300 s of full load
  (about 160 W) stayed at 30 % with the package at 70 °C. Always include a
  hot point.
- Nothing is validated and nothing can be read back. The mailbox accepts any
  count, speed or temperature with status 0, and the stock table, point
  count, minimum PWM and maximum RPM all read 0. Keep your curve on the
  host side.
- Setpoints of 30 % and below hunt between 0 and about 1400 rpm. 35 % is
  the lowest steady setpoint on this board. Roughly: 35 % is 1350 rpm,
  50 % is 2100, 70 % is 2720, 100 % is 3520.
- Both fans on this board share one tach line, so `fan2_input` reads 0.

## Persistence

The table lives in the card's pUnit RAM. It survives the card's runtime
suspend (D3hot), s2idle and a driver unbind/rebind. It is lost on S3
(`deep`) and on a warm reboot, so it has to be re-sent at boot and after
resume.

`nix/xe-fan.nix` is a NixOS module that does exactly that. `xe-fan.service`
is pulled in by a udev rule when the `xe` hwmon device appears, which is
after probe, and by `multi-user.target`. `xe-fan-resume.service` sits on
`sleep.target` and re-sends the curve from `ExecStop` after any wake. Both
were verified across a reboot and an S3 cycle.

```nix
imports = [ ./nix/xe-fan.nix ];
services.xe-fan.enable = true;
services.xe-fan.curve = "0:35,55:35,70:55,85:80,95:100";  # the default
```

On other distributions the same two systemd units are all that is needed: a
oneshot at boot after the driver has probed, and a `sleep.target` unit with
the re-send in `ExecStop=`.

## Protocol

PCODE mailbox at BAR0 offset `0x138124`, with DATA0 at `0x138128` and DATA1
at `0x13812c`. Command `0x7D` (`FAN_SPEED_CONTROL`), `param2 = 0`:

| subcommand | data0 |
|---|---|
| `0x1` | number of points, 1 to 10; 0 returns control to the stock curve |
| `0x2`, once per pair of points, in order | `pt[i] \| pt[i+1] << 16`, where `pt = tempC \| speed% << 8`; high half 0 for an odd last point |

Send the count first. A pair written before the count is never armed, and
each pair takes effect as it is written. The Windows kernel driver
(32.0.101.8509) uses this path for every platform older than Battlemage and
the per-point-then-commit protocol of series 168027 only for Battlemage.

## Caveats

- The tool runs as root and maps BAR0 through sysfs `resource0`, which
  bypasses the kernel's pcode mutex. It checks the READY bit before every
  exchange, and at idle the driver only touches the mailbox on modesets, but
  the kernel is the right long-term home for this.
- It pins the card in D0 through `power/control` for the duration and
  restores the previous setting.
- It refuses to run if the mailbox reads `0xffffffff`, which means the card
  is off the bus.
- The firmware will run the card hot with a bad table. Test a new curve with
  `rpm` and under load before trusting it.

## Provenance

`xe-fan.c`, the NixOS module and the experiment scripts were written with an
AI coding assistant (Claude Code), and the DG2 encoding was worked out from
the Windows driver's fan path. Every measurement quoted here was run on the
hardware and the text was checked against the logs in `evidence/`. Read the
code before running it as root on your card. Anything derived from this for
the kernel should follow the kernel's
`Documentation/process/coding-assistants.rst` and `generated-content.rst`:
disclose the tooling, carry an `Assisted-by: LLM` tag, and be signed off
only by a person who understands the change.

## Layout

- `xe-fan.c`: the tool, a single C file with no dependencies beyond libc
- `tests/`: hardware-independent discovery and validation tests
- `nix/`: NixOS module and package
- `experiments/`: the scripts that established the behaviour described
  above, including `fan-persist-test.sh` (`arm`, `check`, `s2idle`,
  `reboot`, `unbind`) for re-checking persistence on another board
- `evidence/`: raw logs of every measurement quoted here

## License

MIT, the same license as the `xe` driver's source files in the Linux
kernel. See `LICENSE`.
