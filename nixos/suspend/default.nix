# Suspend configuration for the ASUS Zenbook A14 (X1P42100, LCD) on NixOS.
# Import this from your host configuration. Why each piece is here, and what
# was measured, is in ../../docs/suspend.md.
{
  config,
  pkgs,
  ...
}: let
  sleepModules = config.boot.kernelPackages.callPackage ./sleep-modules.nix {};
  pdcWakeFix = config.boot.kernelPackages.callPackage ./pdc-wake-fix.nix {};

  # One line before and one after every suspend: battery energy, the AOSS
  # sleep counters and the first wake-armed IRQ handled on resume.
  # True when the last resume was one nobody asked for: no armed wake IRQ
  # (ADSP battery-percent message, every ~30 s on the charger; charger plug).
  # A key, the touchpad, the power key and lid-open all record one. The
  # wake_after_secs test aid also wakes with no IRQ, so stand down while it is
  # set, unless /run/a14-resleep-test holds an epoch still in the future.
  spuriousWake = pkgs.writeShellScriptBin "a14-spurious-wake" ''
    [ -z "$(cat /sys/power/pm_wakeup_irq 2>/dev/null)" ] || exit 1
    until=$(cat /run/a14-resleep-test 2>/dev/null || echo 0)
    [ "$(date +%s)" -lt "$until" ] && exit 0
    [ "$(cat /sys/module/a14_pdc_wake_fix/parameters/wake_after_secs 2>/dev/null || echo 0)" = 0 ]
  '';

  # Lid open and a wake nobody asked for: idle daemons only restart their
  # timers on input, so the laptop would stay awake. Lid closed is logind's job.
  resleep = pkgs.writeShellScript "a14-resleep" ''
    ${spuriousWake}/bin/a14-spurious-wake || exit 0
    lid_closed() {
      [ "$(busctl get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager LidClosed)" != "b false" ]
    }
    input() { grep -E 'hid-over-i2c|pmic_pwrkey' /proc/interrupts; }
    lid_closed && exit 0
    n=$(cat /sys/power/suspend_stats/success)
    before=$(input)
    sleep 3
    [ "$n" = "$(cat /sys/power/suspend_stats/success)" ] || exit 0
    [ "$before" = "$(input)" ] || exit 0
    lid_closed && exit 0
    echo "a14-resleep: woke with no wake IRQ and no input, suspending again"
    exec systemctl suspend
  '';

  sleepLog = pkgs.writeShellScript "a14-sleep-log" ''
    phase="$1"
    ts=$(date -Is)
    epoch=$(date +%s)
    bat=/sys/class/power_supply/qcom-battmgr-bat
    st=$(cat "$bat/status" 2>/dev/null || echo "-")
    en=$(cat "$bat/energy_now" 2>/dev/null || echo "-")
    ef=$(cat "$bat/energy_full" 2>/dev/null || echo "-")
    extra=""
    if [ "$phase" = "POST" ]; then
      wirq=$(cat /sys/power/pm_wakeup_irq 2>/dev/null || echo "-")
      wact=$(cat "/sys/kernel/irq/$wirq/actions" 2>/dev/null | tr '\n' ',' || echo "-")
      extra=" wake_irq=$wirq($wact)"
    fi
    stats=""
    for s in apss adsp cdsp ddr cxsd aosd; do
      f="/sys/kernel/debug/qcom_stats/$s"
      if [ -r "$f" ]; then
        cnt=$(sed -n 's/^Count:[[:space:]]*//p' "$f" 2>/dev/null | head -n1)
        dur=$(sed -n 's/^Accumulated Duration:[[:space:]]*//p' "$f" 2>/dev/null | head -n1)
        stats="$stats $s=$cnt/$dur"
      fi
    done
    printf '%s %s epoch=%s status=%s energy=%s/%s%s%s\n' "$phase" "$ts" "$epoch" "$st" "$en" "$ef" "$extra" "$stats" >> /var/log/a14-sleep.log
  '';
in {
  hardware.deviceTree = {
    enable = true;
    name = "qcom/x1p42100-asus-zenbook-a14-lcd.dtb";
    filter = "*x1p42100-asus-zenbook-a14-lcd.dtb";
    overlays = [
      {
        # L2J/L3J/L3E feed the USB PHYs and the eDP/PCIe PHYs alike. With
        # dwc3-qcom wakeup disabled (udev rule below) and these rails not held
        # on, the SoC hard-resets in dpm_suspend. Never add a per-overlay
        # `filter` glob: it is a substring match and skips the overlay silently.
        name = "a14-shared-phy-ldos-always-on";
        dtsText = ''
          /dts-v1/;
          /plugin/;
          / { compatible = "asus,zenbook-a14-ux3407qa-lcd"; };
          &{/soc@0/rsc@17500000/regulators-7/ldo2} { regulator-always-on; };
          &{/soc@0/rsc@17500000/regulators-7/ldo3} { regulator-always-on; };
          &{/soc@0/rsc@17500000/regulators-3/ldo3} { regulator-always-on; };
        '';
      }
      {
        # Once the laptop has been through a deep sleep the lid IRQ only
        # delivers the open edge, so closing the lid no longer suspends. Poll
        # the level instead. It has to be a new node: gpio-keys-polled refuses
        # `wakeup-source`, and a node still named gpio-keys is claimed by the
        # IRQ driver by name.
        name = "a14-lid-switch-polled";
        dtsText = ''
          /dts-v1/;
          /plugin/;
          / { compatible = "asus,zenbook-a14-ux3407qa-lcd"; };
          &{/gpio-keys} { status = "disabled"; };
          &{/} {
            lid-switch {
              compatible = "gpio-keys-polled";
              poll-interval = <250>;
              pinctrl-0 = <&hall_int_n_default>;
              pinctrl-names = "default";

              switch-lid {
                label = "lid";
                gpios = <&tlmm 92 1>; /* GPIO_ACTIVE_LOW */
                linux,input-type = <5>; /* EV_SW */
                linux,code = <0>; /* SW_LID */
              };
            };

            /* Wake only, driven by a14_pdc_wake_fix:
             * lid (GPIO 92, level high) returns to Linux once CX is up;
             * ec (GPIO 66, edge falling) latches EC pulses and breaks CX collapse.
             */
            lid-wake {
              compatible = "asus,zenbook-a14-lid-wake";
              interrupts-extended = <&tlmm 92 4>, <&tlmm 66 2>; /* LEVEL_HIGH, EDGE_FALLING */
              interrupt-names = "lid", "ec";
              wakeup-source;
            };
          };
        '';
      }
    ];
  };

  # Leave pd_ignore_unused, clk_ignore_unused and regulator_ignore_unused out:
  # with any of them CX never collapses.
  boot.kernelParams = ["mem_sleep_default=deep"];

  # qcom_adsp_pwr_lmts tells the ADSP about suspend, aoss_cxsd_only keeps the
  # SoC out of AOSD, a14_pdc_wake_fix lets GPIOs wake it.
  boot.extraModulePackages = [sleepModules pdcWakeFix];
  boot.kernelModules = ["qcom_adsp_pwr_lmts" "aoss_cxsd_only" "a14_pdc_wake_fix"];

  services.udev.extraRules = ''
    # With dwc3-qcom wakeup left on, dp_hs_phy_1 woke the laptop 91 ms into deep
    # sleep. Turning it off is only safe with the always-on LDO overlay above.
    ACTION=="add|bind|change", SUBSYSTEM=="platform", KERNEL=="a[0-9a-f]*.usb", DRIVER=="dwc3-qcom", ATTR{power/wakeup}="disabled"
    ACTION=="add|bind|change", SUBSYSTEM=="pci", KERNEL=="0004:00:00.0", ATTR{power/wakeup}="disabled"
    ACTION=="add|bind|change", SUBSYSTEM=="mhi", KERNEL=="mhi0", ATTR{power/wakeup}="disabled"
  '';

  # 1dfa000.crypto and 3d6a000.gmu have no driver, so their providers never
  # reach sync_state and keep INT_MAX boot votes on the interconnects.
  systemd.services.a14-sync-state = {
    description = "Force sync_state on Qualcomm providers after DSP and audio probe";
    wantedBy = ["multi-user.target"];
    after = ["systemd-modules-load.service" "systemd-udev-settle.service"];
    path = [pkgs.coreutils pkgs.findutils pkgs.gnugrep];
    serviceConfig = {
      Type = "exec";
      RemainAfterExit = true;
    };
    script = ''
      i=0
      while [ "$i" -lt 30 ]; do
        grep -q '[0-9]' /proc/asound/cards 2>/dev/null && break
        sleep 1
        i=$((i + 1))
      done
      n=0
      for f in $(find /sys/devices -name state_synced 2>/dev/null); do
        if [ "$(cat "$f" 2>/dev/null)" != "1" ]; then
          if printf 1 > "$f" 2>/dev/null; then
            n=$((n + 1))
          fi
        fi
      done
      echo "a14-sync-state: forced state_synced on $n provider(s)"
    '';
  };

  systemd.services.a14-sleep-log = {
    description = "Log battery and qcom_stats before and after system sleep";
    wantedBy = ["sleep.target"];
    before = ["sleep.target"];
    path = [pkgs.coreutils pkgs.gnused];
    unitConfig.StopWhenUnneeded = true;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${sleepLog} PRE";
      ExecStop = "${sleepLog} POST";
    };
  };

  # Notify the ASUS EC on b94000.i2c (0x5b) around sleep just like Windows
  # Modern Standby, so opening the lid pulses GPIO 66 (EC INT) to break CXSD.
  systemd.services.a14-ec-ms = {
    description = "Notify ASUS EC of Modern Standby entry and exit around sleep";
    wantedBy = ["sleep.target"];
    before = ["sleep.target"];
    unitConfig.StopWhenUnneeded = true;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.python3}/bin/python3 ${../../scripts/a14-ec-ms.py} enter";
      ExecStop = "${pkgs.python3}/bin/python3 ${../../scripts/a14-ec-ms.py} exit";
    };
  };

  # In Modern Standby the ASUS EC pulses GPIO 66 every ~10 min, waking Linux
  # briefly while the lid is closed. Keep logind's post-resume holdoff short
  # so it re-suspends before Wi-Fi re-associates (~5-10 s) instead of idling
  # awake for the 30 s default.
  services.logind.settings.Login.HoldoffTimeoutSec = "3s";

  # On PATH so a desktop's after-resume hook can ask before lighting the panel.
  environment.systemPackages = [spuriousWake];

  systemd.services.a14-resleep = {
    description = "Suspend again after a wake-up nobody asked for";
    wantedBy = ["suspend.target"];
    after = ["suspend.target"];
    path = [pkgs.coreutils pkgs.gnugrep pkgs.systemd];
    serviceConfig.ExecStart = resleep;
  };
}
