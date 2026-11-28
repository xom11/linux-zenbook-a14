# a14_pdc_wake_fix

Out-of-tree module for the ASUS Zenbook A14 (X1P42100). It makes GPIO
interrupts able to wake the laptop from `mem_sleep=deep`. Background and
measurements: [docs/suspend.md](../../docs/suspend.md).

What it does:

1. **PDC wake-enable placement.** `qcom-pdc` treats this SoC as an X1E80100
   and writes the wake-enable bit of each GPIO two banks too low. In a syscore
   suspend callback the module enables the wake-armed GPIO pins in their real
   bank and restores the banks on resume. This is what lets the keyboard and
   touchpad wake the laptop.
2. **Lid-open wake.** An edge on a GPIO does not wake the sleeping SoC, a
   level does. The module binds to an `asus,zenbook-a14-lid-wake` device-tree
   node carrying two named interrupts — `lid` (GPIO 92, `IRQ_TYPE_LEVEL_HIGH`)
   to return to Linux once CX is up, and `ec` (GPIO 66, `IRQ_TYPE_EDGE_FALLING`)
   to break CX collapse and latch the EC's short pulses — drains any stale
   `ec` edge once before arming, and enables both lines only across suspend when
   the lid is closed. Requires notifying the EC of Modern Standby via
   [`../../scripts/a14-ec-ms.py`](../../scripts/a14-ec-ms.py) (with
   `HoldoffTimeoutSec=3s` recommended in `logind.conf`).
3. **`wake_after_secs`** (test aid, default 0). The RTC alarm belongs to the
   firmware, so `rtcwake` does not work. With N written to this parameter the
   next deep sleep ends by itself after N seconds:

   ```sh
   echo 600 | sudo tee /sys/module/a14_pdc_wake_fix/parameters/wake_after_secs
   systemctl suspend
   ```

It refuses to load unless the machine is `qcom,x1p42100` with a v3.0 PDC, and
it does nothing for s2idle (syscore and CPU PM callbacks do not run there).

## Build

Needs the headers of the running kernel (written against 7.3; the syscore API
it uses changed in 6.19).

```sh
make -C /lib/modules/$(uname -r)/build M=$PWD modules
sudo make -C /lib/modules/$(uname -r)/build M=$PWD modules_install
sudo depmod -a
echo a14_pdc_wake_fix | sudo tee /etc/modules-load.d/a14-pdc-wake-fix.conf
sudo modprobe a14_pdc_wake_fix
```

`dmesg` should show `a14_pdc_wake_fix: PDC 0x30000, GPIO pins start at 67`.

On NixOS see [`nixos/suspend/`](../../nixos/suspend).

## Device tree for the lid

Part 2 needs a node the module can bind to. The stock `gpio-keys` lid switch
also has to go, because it stops reporting lid-close after the first deep
sleep (see the suspend notes). As an overlay:

```dts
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
			gpios = <&tlmm 92 1>;        /* GPIO_ACTIVE_LOW */
			linux,input-type = <5>;      /* EV_SW */
			linux,code = <0>;            /* SW_LID */
		};
	};

	lid-wake {
		compatible = "asus,zenbook-a14-lid-wake";
		interrupts-extended = <&tlmm 92 4>, <&tlmm 66 2>; /* LEVEL_HIGH, EDGE_FALLING */
		interrupt-names = "lid", "ec";
		wakeup-source;
	};
};
```

## Checking that it works

```sh
# both wake IRQs should sit at 0 while awake (no interrupt storm)
grep -E 'lid open|ec wake' /proc/interrupts

# which pins it enabled at the last suspend (printed on unload)
sudo rmmod a14_pdc_wake_fix && sudo dmesg | tail -n 1 && sudo modprobe a14_pdc_wake_fix
```

The line shows the six enable banks before and after. With keyboard,
touchpad and the third HID line armed, bank 2 must contain bits 7 and 24 and
bank 4 bit 13 (PDC pins 71, 88, 141).

## Status

A stopgap. The real fix is for `qcom-pdc` not to apply the X1E bank remap on
X1P42100.
