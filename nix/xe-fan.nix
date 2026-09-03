# SPDX-License-Identifier: MIT
# Persistent fan curve for the Arc A770 (DG2) under xe.
#
# The card's pUnit keeps a user fan table in RAM only. Measured 2026-09-02
# (README, "Persistence"): the table survives the
# card's runtime suspend (D3hot), s2idle and an xe unbind/rebind, but is lost
# on a warm reboot and on S3 (`mem_sleep = deep`, slot power is cut). So it
# has to be re-sent (a) once the driver has probed at boot and (b) after every
# resume from sleep. That is exactly what amdgpu does in-kernel
# (smu_restore_dpm_user_profile() in its resume path) and what LACT and
# liquidctl do from userspace (logind PrepareForSleep / a sleep.target unit);
# xe has no fan interface at all for DG2, so it is done here from userspace.
#
# Units:
#   xe-fan.service         applies the curve. Pulled in by a udev rule the
#                          moment the xe hwmon device appears (so it runs after
#                          probe, never before), and by multi-user.target as a
#                          fallback; the apply script waits for the card.
#                          `systemctl stop xe-fan` hands control back to the
#                          firmware's stock curve.
#   xe-fan-resume.service  systemd.special(7) sleep.target pattern: ExecStop
#                          runs after the machine wakes (suspend, hibernate,
#                          s2idle alike) and re-sends the curve. Harmless when
#                          the table survived (same table, milliseconds).
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.xe-fan;
  xe-fan = pkgs.callPackage ./pkgs/xe-fan.nix {};

  # Waits for an xe-bound card that has finished probing (its hwmon exists),
  # then sends the curve, retrying while the card is still coming up: xe-fan
  # refuses to talk to a mailbox that reads 0xffffffff and exits non-zero.
  apply = pkgs.writeShellApplication {
    name = "xe-fan-apply";
    runtimeInputs = [pkgs.coreutils xe-fan];
    text = ''
      CURVE=${lib.escapeShellArg cfg.curve}
      card=""
      for _ in $(seq 1 60); do
        for c in /sys/class/drm/card[0-9]*; do
          [ -L "$c/device/driver" ] || continue
          [ "$(basename "$(readlink "$c/device/driver")")" = xe ] || continue
          [ -d "$c/device/hwmon" ] || continue
          card=$c; break
        done
        [ -n "$card" ] && break
        sleep 1
      done
      if [ -z "$card" ]; then
        echo "xe-fan: no probed xe card after 60 s; not applying" >&2
        exit 1
      fi
      if [ "$(cat "$card/device/power/runtime_status")" = error ]; then
        echo "xe-fan: $card runtime PM is in the 'error' state (wedged?); not applying" >&2
        exit 1
      fi
      for i in $(seq 1 15); do
        if xe-fan curve "$CURVE"; then
          echo "xe-fan: curve $CURVE sent to $(basename "$(readlink -f "$card/device")") (attempt $i)"
          exit 0
        fi
        sleep 2
      done
      echo "xe-fan: giving up after 15 attempts" >&2
      exit 1
    '';
  };
in {
  options.services.xe-fan = {
    enable = lib.mkEnableOption "persistent user fan curve for the Arc A770 (xe)";

    curve = lib.mkOption {
      type = lib.types.strMatching "([0-9]+:[0-9]+)(,[0-9]+:[0-9]+)*";
      # Package temperature (temp2) -> fan %. The firmware interpolates
      # linearly between points and holds the last speed above them; xe-fan
      # appends the sentinel point the firmware needs. Measured on this card:
      # 35 % (~1350 rpm) is the lowest setpoint that does not hunt; the package
      # idles at 50 C on the desktop and plateaus near 70 C under a 160 W load
      # with the fan at 30 %, so this curve gives a steady, quiet idle and
      # ~55 % (~2200 rpm) at that load. Always keep a hot point: the firmware
      # applies no safety floor of its own (30 % flat under full load stayed
      # at 30 %).
      default = "0:35,55:35,70:55,85:80,95:100";
      example = "0:35,60:40,80:70,90:100";
      description = ''
        Fan curve as TEMP_C:PERCENT points, non-decreasing in both, up to 9
        points, evaluated on the GPU package temperature. Sent with
        `xe-fan curve` at boot and after every resume.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [xe-fan apply];

    # Start (or re-run, harmlessly) as soon as the xe hwmon device exists,
    # i.e. after probe. Also fires on a driver rebind, where the table would
    # have survived anyway.
    services.udev.extraRules = ''
      ACTION=="add", SUBSYSTEM=="hwmon", ATTR{name}=="xe", TAG+="systemd", ENV{SYSTEMD_WANTS}+="xe-fan.service"
    '';

    systemd.services.xe-fan = {
      description = "Arc A770 user fan curve (xe-fan)";
      wantedBy = ["multi-user.target"];
      after = ["systemd-udevd.service"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${apply}/bin/xe-fan-apply";
        # `systemctl stop xe-fan` -> firmware stock curve. Ignored on failure
        # (card gone at shutdown, or wedged).
        ExecStop = "-${xe-fan}/bin/xe-fan auto";
      };
    };

    # systemd.special(7): "To hook program code after the actual system sleep
    # operation (i.e. to be run after the system woke up again), place the
    # command in ExecStop= instead, and make sure to enable StopWhenUnneeded=
    # and RemainAfterExit=." Same shape as NixOS's own sleep-actions.service.
    systemd.services.xe-fan-resume = {
      description = "Re-send the Arc A770 fan curve after resume";
      wantedBy = ["sleep.target"];
      before = ["sleep.target"];
      unitConfig = {
        DefaultDependencies = false;
        StopWhenUnneeded = true;
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.coreutils}/bin/true";
        ExecStop = "${apply}/bin/xe-fan-apply";
      };
    };

    # wheel may start/stop/restart the unit without a password, like lowpower.
    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (action.id == "org.freedesktop.systemd1.manage-units" &&
            action.lookup("unit") == "xe-fan.service" &&
            subject.isInGroup("wheel")) {
          return polkit.Result.YES;
        }
      });
    '';
  };
}
