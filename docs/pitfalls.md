# Pitfalls on the Zenbook A14 (X1P42100)

Things that failed silently or cost a reinstall. Measured on a UX3407QA with
mainline 7.3.x unless noted. Suspend has its own page: [suspend.md](suspend.md).

## Wi-Fi and Bluetooth (WCN6855)

- **Windows Fast Startup wedges the WCN6855 for the next Linux boot.** Wi-Fi
  is `up` but scans return 0 APs, and Bluetooth logs
  `hci0: command 0xfc00 tx timeout (-110)`. Set `HiberbootEnabled = 0` in
  Windows. If it is already wedged: shut down completely, unplug the charger
  for 15 seconds, power on.
- **A hard reset has the same effect.** After the SoC reset during a suspend
  test, a warm `reboot` came back without Wi-Fi and Bluetooth every time; only
  the cold power cycle above cleared it.
- **Do not replace the linux-firmware Wi-Fi/BT files with the Windows
  `_WOS-1` blobs, and do not set `pcie_aspm.policy=powersupersave`.** Each of
  the two left `ath11k_pci` deaf on this machine. linux-firmware 20261019
  already carries the right files for the UX3407Q.
- `ath11k` printing `Failed to set the requested Country regulatory setting
  (-22)` at boot is harmless; 2.4 and 5 GHz scanning work.

## Firmware that has to come from Windows

Only the DSP and GPU blobs. Eleven files, under
`qcom/x1p42100/ASUSTeK/zenbook-a14/` in the firmware path:

```
adsp_dtbs.elf  adspr.jsn  adsps.jsn  adspua.jsn  battmgr.jsn
cdsp_dtbs.elf  cdspr.jsn  qcadsp8380.mbn  qccdsp8380.mbn
qcdxkmsuc8380.mbn  qcdxkmsucpurwa.mbn
```

They are needed in the initrd as well, together with
`qcom/gen71500_gmu.bin`, `qcom/gen71500_sqe.fw` and
`qcom/x1p42100/gen71500_zap.mbn`.

## Kernel modules

- Blacklist only `qcom_iris` (the camera ISP has no upstream support on this
  SoC yet). Leave `qcom_q6v5_pas` to load at boot: loading it on a running
  system makes `ucsi_glink` reset the USB-C ports for about two seconds.
- Of the out-of-tree EC driver's two modules, load `hid_asus_ec` only.
  `asus_zenbook_a14_ec` fails with `-EOPNOTSUPP` on a mainline kernel because
  `platform_profile` needs a patch.
- **Never unbind `pci-pwrctrl-pwrseq` on a running system.** It panics and
  reboots immediately.
- `rtcwake` does not work: the PMIC RTC alarm is owned by the firmware
  (`qcom,no-alarm`).

## Dual boot with Windows

- Do not repartition with an automatic tool. Leave the Qualcomm firmware
  partitions (the first eleven), the MSR, `RECOVERY` and `MYASUS` alone, and
  do not reformat the Windows ESP.
- What works: mount the existing Windows ESP as the EFI system partition,
  add a separate XBOOTLDR partition for the Linux kernels, and let
  systemd-boot load kernel plus
  `qcom/x1p42100-asus-zenbook-a14-lcd.dtb`. Windows shows up in the
  systemd-boot menu on its own.
- Keep the RTC in local time if both systems should agree on the clock.

## NixOS

- `networking.wireless.enable = lib.mkForce false` removes the
  `wpa_supplicant` D-Bus service and NetworkManager then shows Wi-Fi as
  `unavailable`, with no error.
- `nixos-install --impure` evaluates the flake against the live ISO's `/`,
  not `/mnt`. If the configuration reads a host path at evaluation time
  (for example a firmware directory under `/etc`), that path has to exist in
  both places or the installed system is built without it.
- A file that was never `git add`-ed does not exist as far as a flake is
  concerned. `nix eval` passes and the module is simply missing.
- `hardware.deviceTree.overlays[].filter` is a **substring** match, unlike
  `hardware.deviceTree.filter`, which is a glob. `filter = "*…-lcd.dtb"` on
  an overlay skips it with a green build and one line saying
  `Skipping overlay`. An overlay whose `compatible` does not intersect the
  DTB's is skipped the same way. Check on the booted machine:
  `ls /sys/firmware/devicetree/base/<node>/<property>`.
- Overlays can reference labels (`&tlmm`): the kernel DTBs are built with
  `__symbols__`. They cannot delete a property; to get rid of one, disable
  the node and add a new one.
