# Minimal NixOS Boot-Test ISO for ASUS ZenBook A14

Goal: produce the smallest aarch64 NixOS installer ISO that **boots** on this hardware. No firmware, no out-of-tree modules, no desktop — just kernel + busybox-style installer.

The official NixOS 25.11 ISO ships with kernel 6.12 LTS, which lacks the `x1p42100-asus-zenbook-a14` device tree (merged via the 6.18 cycle). This flake forces `linuxPackages_latest` from `nixos-unstable`, which currently points at mainline Linux 7.0+.

## Files

| File | Purpose |
|---|---|
| `flake.nix` | Pin nixpkgs (unstable) + define ISO output |
| `iso.nix`   | Import minimal-installer profile + override kernel |

## Build

Run on the A14 itself (native aarch64), or on any other aarch64-linux machine:

```bash
cd nixos
nix build .#default
ls -lh result/iso/
```

Output: `result/iso/nixos-zenbook-a14-min-*.iso` (~800MB–1.2GB).

## Flash to USB

```bash
sudo dd if=result/iso/nixos-zenbook-a14-min-*.iso of=/dev/sdX bs=4M status=progress conv=fsync
```

Replace `/dev/sdX` with your USB device (verify with `lsblk`).

## What this ISO does NOT include

Deliberately excluded — to be added back in `configuration.nix` after install succeeds:

- Adreno GPU firmware (Qualcomm-proprietary, requires manual download)
- `hid-asus-ec` Fn-keys kernel module
- Audio (audioreach-topology, alsa-ucm-conf overrides)
- Wi-Fi firmware and quirks

If first boot fails, the problem is kernel/DT — not these.

## After the install: suspend

[`suspend/`](./suspend) is a NixOS module with everything that was needed to make suspend on this laptop cheap and wakeable (kernel modules, device-tree overlays, udev rules, a per-suspend log). Import it from your host configuration:

```nix
imports = [ ./path/to/linux-zenbook-a14/nixos/suspend ];
```

It builds three out-of-tree modules against your kernel, so it needs a kernel with headers available (any `linuxPackages_*`). What each part does and how it was measured is in [`../docs/suspend.md`](../docs/suspend.md); NixOS-specific traps are in [`../docs/pitfalls.md`](../docs/pitfalls.md#nixos).

After a rebuild and reboot:

```sh
lsmod | grep -E 'qcom_adsp_pwr_lmts|aoss_cxsd_only|a14_pdc_wake_fix'
ls /sys/firmware/devicetree/base/soc@0/rsc@17500000/regulators-7/ldo2/regulator-always-on
ls /sys/firmware/devicetree/base/lid-switch
grep -E 'lid open|ec wake' /proc/interrupts
systemctl list-dependencies sleep.target | grep a14-ec-ms
tail -n 2 /var/log/a14-sleep.log   # after one suspend
```
