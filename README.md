# ASUS ZenBook A14 (Snapdragon X Plus)

This device runs a Snapdragon ARM chip (`x1p42100`) with limited Linux support. The fixes below are required after a fresh **Ubuntu 26.04** install and have been verified on kernel **`7.0.0-32-qcom-x1e`** (Ubuntu Concept X1E PPA).

> Mainline Linux 7.0 was released on 2026-04-12 and includes Adreno X1-45 GPU support and the `x1p42100-asus-zenbook-a14` device tree (merged via the 6.18 cycle). The PPA kernel above adds further Qualcomm patches on top.

For a minimal NixOS boot-test ISO (kernel 7.0, server/minimal, no firmware bundled), see [`nixos/`](./nixos/).

More notes, written while running NixOS on mainline 7.3 on the same machine:

- [Suspend power and wake-up](docs/suspend.md) — from ~0.55 W to ~0.16 W while suspended (vs 0.13 W Windows Modern Standby), and fixing keyboard/touchpad and lid-open wake
- [Pitfalls](docs/pitfalls.md) — Wi-Fi after Windows, firmware, dual boot, NixOS traps
- [`modules/a14-pdc-wake-fix`](modules/a14-pdc-wake-fix) — kernel module that lets GPIO interrupts wake the laptop
- [`scripts/a14-ec-ms.py`](scripts/a14-ec-ms.py) — notify the ASUS EC of Modern Standby around sleep so lid open wakes the SoC
- [`nixos/suspend`](nixos/suspend) — the NixOS side of the suspend setup

## Internet (First Boot)

Connect a smartphone via USB tethering — Wi-Fi does not work out of the box.

## Wi-Fi

Follow the driver instructions at [linux-x1e80100-zenbook-a14](https://github.com/alexVinarskis/linux-x1e80100-zenbook-a14).

## Battery

```bash
sudo apt install ubuntu-x1e-settings qcom-firmware-extract -y
sudo qcom-firmware-extract
```

## Power & GPU (Resolved)

The default Ubuntu 26.04 kernel (6.17 generic) has no GPU acceleration or CPU frequency scaling for X1P42100, resulting in ~10W idle power draw with software rendering. The fix is the X1E PPA kernel:

```bash
sudo add-apt-repository -y ppa:ubuntu-concept/x1e
sudo apt install -y linux-qcom-x1e
sudo reboot
```

This installs kernel `7.0.0-32-qcom-x1e` which includes:
- **Adreno X1-45 GPU** driver (`compatible = "qcom,adreno-43030c00"` in DTB)
- **CPU frequency scaling** via SCMI (`schedutil` governor, 1.9–2.9 GHz)
- Proper device tree for X1P42100

Results: idle power dropped from **~10W to ~4.6W** (on par with Windows).

### GPU Firmware

GPU firmware from Qualcomm's Windows Graphics Driver should be installed for full acceleration:

```bash
cd /tmp
git clone https://github.com/alejandroqh/qcom-firmware-updater.git
cd qcom-firmware-updater
sudo apt install 7zip msitools unzip curl -y
bash qcom-firmware-updater.sh --url "https://softwarecenter.qualcomm.com/api/download/software/tools/Windows_Graphics_Driver/Windows/ARM64/260228031.0.148.0/Windows_Graphics_Driver.Core.260228031.0.148.0.Windows-ARM64.zip"
```

### Additional Power Tweaks

```bash
# PCIe ASPM (add to GRUB_CMDLINE_LINUX_DEFAULT in /etc/default/grub):
#   pcie_aspm.policy=powersupersave
# Careful: on mainline 7.3 this setting left the Wi-Fi card (ath11k_pci) deaf
# on this machine. Check `nmcli dev wifi list` after enabling it.

# Disable unnecessary services:
sudo systemctl disable docker.service containerd.service docker.socket
sudo systemctl disable cups-browsed.service ModemManager.service
```

## Suspend

Out of the box the laptop loses about 1.35 %/h while suspended, because the SoC never leaves its active power state, and afterwards only the power key can wake it. With the changes described in [docs/suspend.md](docs/suspend.md) it draws about 0.16–0.17 W (0.39 %/h, vs 0.13 W on Windows Modern Standby) and both the keyboard and opening the lid wake it again. Short version:

- drop `pd_ignore_unused`, `clk_ignore_unused` and `regulator_ignore_unused` from the kernel command line and force `sync_state` on the providers that never get it;
- keep `mem_sleep` on `deep`;
- load `qcom_adsp_pwr_lmts` and `aoss_cxsd_only` from [x1e-sleep](https://github.com/justririll/x1e-sleep);
- disable `dwc3-qcom` wake-up, with three shared PHY regulators marked always-on;
- load [`a14_pdc_wake_fix`](modules/a14-pdc-wake-fix) so GPIO interrupts can wake the SoC;
- replace the `gpio-keys` lid switch with a polled one, or closing the lid stops suspending after the first sleep;
- run [`scripts/a14-ec-ms.py`](scripts/a14-ec-ms.py) around `sleep.target` to notify the ASUS EC of Modern Standby so opening the lid wakes the laptop from `cxsd`.

Check with `sudo cat /sys/kernel/debug/qcom_stats/cxsd` before and after a suspend: if `Count` does not grow, the SoC did not sleep.

## Fn Keys

Build and install the [zenbook-a14-EC](https://github.com/serdeliuk/zenbook-a14-EC) kernel module. Must be rebuilt after each kernel upgrade:

```bash
cd /tmp
git clone https://github.com/serdeliuk/zenbook-a14-EC.git
cd zenbook-a14-EC
make
sudo cp hid-asus-ec.ko /lib/modules/$(uname -r)/kernel/drivers/hid/
sudo depmod -a
sudo modprobe hid-asus-ec
echo "hid-asus-ec" | sudo tee /etc/modules-load.d/hid-asus-ec.conf
```

## Audio

Requires upstream `alsa-ucm-conf` and `linux-firmware`. See [audio configuration](https://github.com/alexVinarskis/linux-x1e80100-zenbook-a14?tab=readme-ov-file#audio-configuration).

### Audioreach Topology

```bash
git clone https://github.com/linux-msm/audioreach-topology/
cd audioreach-topology
cmake . && cmake --build .
sudo cp qcom/x1e80100/ASUSTeK/zenbook-a14/X1E80100-ASUS-Zenbook-A14-tplg.bin \
  /lib/firmware/updates/qcom/x1e80100/X1E80100-ASUS-Zenbook-A14-tplg.bin
```

### ALSA UCM Config

```bash
curl -L -o alsa-ucm-conf.tar.gz https://github.com/alsa-project/alsa-ucm-conf/archive/refs/heads/master.tar.gz
sudo tar xvzf alsa-ucm-conf.tar.gz -C /usr/share/alsa --strip-components=1 --wildcards "*/ucm" "*/ucm2"
```
