# Suspend power and wake-up on the Zenbook A14 (X1P42100)

Notes from getting suspend on this laptop from "drains like it is half awake"
to roughly what Windows Modern Standby draws, and from finding out why almost
nothing could wake it afterwards.

- Machine: ASUS Zenbook A14 UX3407QA, Snapdragon X `X1P42100`, LCD variant
- Kernel: mainline 7.3.5 (NixOS `linuxPackages_latest`), DTB
  `qcom/x1p42100-asus-zenbook-a14-lcd.dtb`
- Boot: stock firmware, Linux at **EL1** under the Qualcomm hypervisor
- Measured on 2026-11-28. Everything below is one machine; treat single
  observations as such.

## Result

| | Linux before | Linux after | Windows Modern Standby (same laptop) |
|---|---|---|---|
| Drain while suspended | ~0.55 W (1.35 %/h) | **0.16–0.17 W** (0.39 %/h); ~0.20 W with lid-open wake enabled | **0.13 W** (134 mW) |
| `cxsd` / `ddr` residency | 0 % | 99.8–99.9 % | 99.3–99.4 % DRIPS |
| ADSP wake-ups while suspended | ~100 /s | 0.02 /s | — |
| Lid close suspends | first time after boot only | every time | yes |
| Keyboard wakes the laptop | no | yes | yes (3 wakes in log) |
| Lid open wakes the laptop | no | yes | yes (37 wakes in log) |
| Hard reset in a long sleep | not tried | none in 2 h 10 min | — |

"Linux before" is an 8 h 40 min night on battery; "Linux after" is 2 h 10 min
on battery (348 mWh, 29 steps of the fuel gauge) at 161 mW plus a 30 min run
at 168 mW. "Windows Modern Standby" is the `powercfg /sleepstudy` history on
the same laptop across 28 days (427 h on battery; long sessions 122–161 mW),
leaving Linux within ~30 mW (~0.07 %/h on a 41 Wh battery).

## Measuring: what tells the truth

`/sys/power/suspend_stats` is useless here. It reported 12 clean suspends for
the night in which the SoC never left its active power state.

The numbers that matter are the AOSS sleep counters:

```sh
sudo cat /sys/kernel/debug/qcom_stats/{ddr,cxsd,aosd,adsp,apss}
```

`Count` is how often a state was entered; `Accumulated Duration` is in arch
timer ticks (19.2 MHz). `cxsd` is CX collapse, `ddr` is DDR low-power mode,
`aosd` is XO shutdown. If `cxsd` does not grow across a suspend, nothing else
you tune matters.

Read them, and `energy_now`, right before and right after each suspend and
compute the difference. `energy_now` on this battery moves in **12 mWh steps**,
so a five-minute sleep is one step and tells you nothing about watts; use at
least half an hour.

`/sys/power/pm_wakeup_irq` does **not** tell you what woke the machine. It is
the first wake-armed IRQ handled after resume. Open the lid while it sleeps,
press the power key, and it will name the lid, although the lid woke nothing.
To see the real cause, enable `irq:irq_handler_entry` and
`power:suspend_resume` in ftrace before suspending and read the IRQs right
after `machine_suspend[3] end`.

There is no RTC alarm (`qcom,no-alarm`: the firmware owns it), so `rtcwake`
cannot end a suspend. Two ways to test without a hand on the laptop:

- `echo devices > /sys/power/pm_test` (or `core`) and then
  `echo mem > /sys/power/state`. This resumes by itself after 5 s but never
  reaches the firmware. Do not use `systemctl suspend` with `pm_test`: it
  returns at once, your script resets `pm_test` before the kernel suspends,
  and you get a real suspend that nobody can wake.
- The `wake_after_secs` parameter of the module in
  [`modules/a14-pdc-wake-fix`](../modules/a14-pdc-wake-fix), which arms the
  EL1 virtual timer just before the firmware call. A 90 s setting gave exactly
  90.0 s of APSS sleep.

## What kept the SoC awake

In the order they had to be removed.

### 1. Bring-up kernel parameters

`pd_ignore_unused`, `clk_ignore_unused` and `regulator_ignore_unused` are in
every "how to boot this laptop" recipe. `pd_ignore_unused` alone kept four
GDSCs under CX on. Remove all three once the machine boots without them.

### 2. Providers that never reach `sync_state`

`1dfa000.crypto` and `3d6a000.gmu` have no bound driver, so the interconnect
providers and two clock controllers wait for them forever and keep their boot
votes: 65 interconnect nodes sat at `INT_MAX`. Nothing in the log says so.

```sh
grep -c 2147483647 /sys/kernel/debug/interconnect/interconnect_summary
find /sys/devices -name state_synced -exec grep -L 1 {} +
```

Forcing it after boot is enough:

```sh
for f in $(find /sys/devices -name state_synced); do
  [ "$(cat "$f")" = 1 ] || echo 1 | sudo tee "$f" >/dev/null
done
```

The configuration here does it once the DSPs and the sound card have probed,
so that nothing is still coming up when the boot votes go away.

### 3. `mem_sleep` must be `deep`

`/sys/power/mem_sleep` shows `s2idle [deep]`, and `deep` (PSCI
`SYSTEM_SUSPEND`) is the default. Keep it. Other X1E laptops at EL1 report
that plain s2idle never collapses APSS because `tick_freeze()` disables the
virtual timer and the hypervisor then has no wake deadline. With the
`cntv_arm` module from
[book4-edge-linux](https://github.com/n1c0la84/book4-edge-linux) s2idle did
reach `cxsd` 95 % here too, but it fixed none of the wake-up problems below,
so there was no reason to switch.

### 4. The ADSP power-limits timer

After 1–3, a suspend reached all three states but was thrown out of them 25
times a second:

| ~4 min deep sleep on battery | ADSP wake-ups | `cxsd` | Drain |
|---|---|---|---|
| without the standby message | 26.4 /s | 5996 entries, 87.9 % | ~0.36 W |
| with it | 0.4 /s | 1 entry, 98.5 % | ~0.16 W |

The ADSP runs a timer that wakes it about 100 times a second until it is told
the system is in standby. Windows sends that as a 24-byte message on the
rpmsg channel `APPS_ADSP_PWR_LMTS_GLINK_PORT`; on Linux the channel exists
and nothing is bound to it. The `qcom_adsp_pwr_lmts` module from
[x1e-sleep](https://github.com/justririll/x1e-sleep) sends it from its
suspend and resume callbacks.

You can check the effect without suspending, through `rpmsg_char`: create an
endpoint named `APPS_ADSP_PWR_LMTS_GLINK_PORT` on the ADSP's `rpmsg_ctrl`
device and write `{24, 1, 1, state, 0, 0}` as six little-endian `u32`.
`state = 1` took the ADSP from 101.7 wake-ups per second to 0.0, `state = 0`
brought it back.

The same message is reported to **crash the ADSP firmware of the Samsung
Galaxy Book4 Edge**. It is fine on this ASUS firmware; do not assume it for
another vendor.

### 5. AOSD

This laptop does enter AOSD (98.5 % in the run above). Both x1e-sleep
(Vivobook S15) and book4-edge-linux report a hard reset about once an hour
while the SoC sits in AOSD, and both block it with
`{class: aoss_slp, res: sleep, val: disable}` over QMP; the debugfs file
`qcom_aoss/prevent_aoss_sleep` sends that message without `val`, which is
why they use a module (`aoss_cxsd_only`). It is blocked here as well. With it
blocked, the 2 h 10 min sleep crossed two one-hour marks without a reset.
Nobody has run this laptop for more than an hour with AOSD allowed.

### 6. USB wake-up and three shared LDOs

With `dwc3-qcom` wake-up enabled (the default), `dp_hs_phy_1` woke the laptop
91 ms into its first real deep sleep. With it disabled and nothing else
changed, the SoC **hard-reset in `dpm_suspend`**, three times out of three,
including under `pm_test=devices`, and the following warm boot had no Wi-Fi
or Bluetooth until a cold power cycle.

`vreg_l2j_1p2`, `vreg_l3j_0p8` and `vreg_l3e_1p2` supply the USB PHYs and
also the eDP and PCIe PHYs. Marking those three `regulator-always-on` made
the wake-up-disabled configuration survive. That the rails are the mechanism
is an inference from this one change, not something measured on the rails.

```
ACTION=="add|bind|change", SUBSYSTEM=="platform", KERNEL=="a[0-9a-f]*.usb", DRIVER=="dwc3-qcom", ATTR{power/wakeup}="disabled"
```

Wake-up on the WCN6855 root port (`0004:00:00.0`) and `mhi0` is disabled the
same way.

## Waking up

Once the SoC really slept, only two things could wake it: the power key and a
message from the ADSP. Keyboard, touchpad and lid did nothing.

### The PDC wake-enable bits are in the wrong bank

`qcom-pdc` matches this SoC as `qcom,x1e80100-pdc` and applies the X1E
workaround that writes `IRQ_ENABLE_BANK[n]` for banks 2–4 into banks 0–2. The
PDC in the X1P42100 (version 3.0) stores those registers where they are
written. Reading them back shows it: with the keyboard (PDC pin 88), touchpad
(71) and a third HID line (141) enabled, the banks read

```
bank0=00002080 bank1=00000000 bank2=00002000 bank3=0 bank4=0 bank5=0
```

which is exactly what "read bank *n*, set the bit, write bank *n*−2" produces
on a PDC without the X1E bug, and not what any of those three pins needs
(bank 2 bits 7 and 24, bank 4 bit 13). No GPIO was ever wake-enabled.

Setting the bits from user space through `/dev/mem` does not survive: the
driver rewrites the banks on the way into suspend.
[`modules/a14-pdc-wake-fix`](../modules/a14-pdc-wake-fix) does it in a syscore
suspend callback, after the IRQ core is done: it walks the wake-armed IRQs,
finds the ones routed through the PDC, enables exactly those GPIO pins in
their real bank, and restores the banks on resume. Control: same boot, same
suspend, keys pressed — without the module nothing, with it the laptop woke
and logged the keyboard as the wake IRQ. Repeated three times.

This is a kernel bug for X1P42100 and belongs upstream; the module is a
stopgap.

### Edge interrupts latch, level interrupts wake

With the enable bit in the right place the keyboard (level-low) woke the
laptop; an edge-triggered lid interrupt on GPIO 92 still did not. The PDC
recorded the edge (`IRQ_CFG` bit 4 was set after resume) but no interrupt
reached the CPU until something else woke it. Clearing the latch before
suspend made no difference.

### The lid

Two separate problems.

**Closing the lid stops suspending after the first deep sleep.** The stock
`gpio-keys` lid switch keeps delivering the open edge and loses the close
edge; logind never sees "Lid closed" and the laptop stays awake shut. The
GPIO level itself always reads correctly. Rebinding `gpio-keys` does not
bring the edge back. The fix that held is to read the level instead:
disable the `gpio-keys` node and add a `gpio-keys-polled` one. Two things
make the obvious overlay fail: `gpio-keys-polled` refuses a child that has
`wakeup-source` (`probe … failed with error -22`), and a node still called
`gpio-keys` is bound by the built-in IRQ driver by name even after its
`compatible` changes.

**Opening the lid wakes the laptop only when three pieces work together.**
Reversing Windows' ACPI DSDT (`\_SB.PEP0._DSM` and `\_SB.I2C6`) showed that
Windows notifies the ASUS embedded controller (I2C `0x5b` on `b94000.i2c`)
around sleep, and controlled A/B tests on a clean boot confirmed all three
requirements:

1. **EC Modern Standby notification ([`scripts/a14-ec-ms.py`](../scripts/a14-ec-ms.py)):**
   sends the one-time per-boot init `ECCW(0x02, 0x86, 1)` (DSDT `S4RE` path),
   clears `0xC4/0x4F`, and writes `0x02/0x81=0` (display off), `0x02/0x85=1`
   (Modern Standby entry) and `0x02/0x84=1` (Lowest Power State entry) before
   sleep, then reverses them and clears the event on resume. The third write
   is not needed for wake-up, but without it the LED on the side of the
   chassis blinks for as long as the laptop sleeps; with it the LED goes
   dark, as it does under Windows.
2. **EC interrupt line (`GPIO 66`, PDC pin 142, `IRQ_TYPE_EDGE_FALLING`):**
   while in Modern Standby, opening the lid makes the EC pulse GPIO 66 low
   (event `0x80`), which breaks `cxsd` CX collapse. Without pin 142 armed in
   the PDC, opening the lid never exits `cxsd`. Using `IRQ_TYPE_EDGE_FALLING`
   (matching the Windows DSDT `_AEI` entry) with a one-shot stale-edge drain
   before arming is critical: in Modern Standby the EC also emits a brief
   pulse every ~10 minutes (even with `ECCW(0x02, 0x84, 1)` sent). With
   `IRQ_TYPE_LEVEL_LOW`, that pulse broke `cxsd` at 603–604 s and returned
   high before the GIC sampled it, leaving the SoC stalled outside `cxsd`
   until the lid opened (52–71 % `cxsd` over 14–19 min). With
   `IRQ_TYPE_EDGE_FALLING`, the GIC latches the pulse cleanly (`wake_irq=210
   ec wake`, 99.3 % `cxsd` during sleep across a 27 m 37 s test), letting
   `logind` re-suspend instead of stalling.
3. **Lid level IRQ (`GPIO 92`, PDC pin 138, `IRQ_TYPE_LEVEL_HIGH`):** because
   GPIO 66 is only a short pulse, GPIO 92 staying high in the GIC returns from
   PSCI to Linux immediately once CX comes back up. With pin 142 armed and
   GPIO 92 disabled, `qcom_stats/cxsd` exited at the exact moment the lid
   opened (23.7 s), but the SoC stalled in EL2/PSCI for 19 s until a key was
   pressed.

Both wake lines in `lid-wake` are enabled by `a14_pdc_wake_fix` only across
suspend and only when the lid is closed. Because the EC wakes the laptop
every ~10 minutes while in Modern Standby, set `HoldoffTimeoutSec=3s` in
`/etc/systemd/logind.conf` (instead of the 30 s default) so `logind`
re-suspends before Wi-Fi re-associates (~5–10 s) rather than burning ~27 s
awake each cycle. Check that logind actually picked the value up:
`nixos-rebuild switch` (and editing the file by hand) does not restart
`systemd-logind`, so the setting sits unused until a reboot or
`systemctl kill -s HUP systemd-logind`, which reloads it in place.

```sh
busctl get-property org.freedesktop.login1 /org/freedesktop/login1 \
  org.freedesktop.login1.Manager HoldoffTimeoutUSec
```

Measured with lid-open wake enabled (EC in Modern Standby, waking every
~10 minutes): a 5 h 57 min night with the holdoff still at 30 s averaged
305 mW, 37 % of it spent in 34 awake gaps of 26–27 s. With the 3 s holdoff
in effect, 1 h 46 min on battery averaged 199 mW and the sleep log shows no
awake gap between a wake and the next suspend. That is about 35 mW above
the 161–168 mW measured before the EC notification was added; the periodic
EC wake is the price of lid-open wake. On non-NixOS distros, pair the module and DT overlay with
a systemd unit around `sleep.target`:

```ini
[Unit]
Description=Notify ASUS EC of Modern Standby entry and exit around sleep
Before=sleep.target
StopWhenUnneeded=yes

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/a14-ec-ms.py enter
ExecStop=/usr/local/bin/a14-ec-ms.py exit
```

Confirmed on a clean reboot: a 22 s lid-closed deep sleep (`cxsd` 18.5 s,
`aosd` 0) woke immediately on lid open (`wake_irq=209 lid open`) with 0 kernel
warnings, and a 3 m 19 s deep sleep (`cxsd` 194.4 s / 97.7 %) woke on keyboard.

Suspending with the lid open and an edge-type lid wake IRQ armed woke the
laptop after exactly 5 min 3 s (seen once), the same thing x1e-sleep
describes for the Vivobook S15.

### The laptop wakes when the battery percentage changes

The ADSP polls the battery on a 5-minute grid and tells the application
processor over GLINK when the rounded percentage changes. In `deep` any
unmasked interrupt ends the suspend, armed or not, so the laptop resumes with
an empty `pm_wakeup_irq`; ftrace shows `ipcc_0` and the ADSP `glink-smem`
line as the first IRQs. At 0.16 W that is once every 2.5 hours (at 0.55 W it
was eleven times a night; on the charger, every few minutes).

With the lid closed logind suspends again after `HoldoffTimeoutSec` (30 s
by default; 3 s recommended with the EC Modern Standby hook). With the lid
open nothing does by default: idle daemons such as swayidle only restart
their timers on input, so the laptop stays awake until someone comes back.
The NixOS module adds `a14-resleep.service` for that case. It runs after
`suspend.target` and suspends again when `/sys/power/pm_wakeup_irq` is
empty, the lid is open, and the keyboard, touchpad and power-key interrupt
counts do not move for 3 s. A wake by key, touchpad, power key or lid
records a wake IRQ and is left alone. It stands down while
`wake_after_secs` is set, because that test aid also wakes with no IRQ;
writing an epoch that is still in the future to `/run/a14-resleep-test`
overrides that for testing.

On the charger these wake-ups come every ~33 s (22 in 16 min, lid open).
The check is therefore also installed as a command, `a14-spurious-wake`
(exit 0 = nobody caused this wake), so the desktop's after-resume hook can
leave the panel off instead of flashing the lock screen each time. With
swayidle that is a hook that runs `a14-spurious-wake` and, when it succeeds,
powers the outputs off (`wlopm --off '*'`) rather than on.

## Tried and dropped

- `pcie_port_pm=force`: not needed. It was suspected of the hard resets,
  which turned out to come from the USB wake-up change.
- Turning `gpio-keys` wake-up off around suspend, and rebinding `gpio-keys`:
  neither brings the lid close edge back.
- An edge-triggered `gpio-keys` key on the lid GPIO as a wake source: does
  not wake, and went with the 5-minute self wake-up with the lid open.
- Writing the PDC enable bits from user space: overwritten by the driver
  during suspend.
- Switching PDC GPIO mode to secondary/latch (`PDC_GPIO_INT_CTL_ENABLE` via
  SCM): did not make GPIO 92 wake from `cxsd` on its own.
- Keeping CX awake across suspend: GPIO 92 woke on lid open immediately
  (confirming the hall sensor stays powered), but brought drain back to
  ~0.5 W.
- Lid-open wake with only EC `ms-enter` + GPIO 92 (never exits `cxsd`) or
  only EC `ms-enter` + GPIO 66 without GPIO 92 (exits `cxsd` then stalls until
  a GIC IRQ arrives).
- `IRQ_TYPE_LEVEL_LOW` on GPIO 66: misses the EC's brief ~10-minute Modern
  Standby pulse and leaves the SoC stalled outside `cxsd` until lid open.
- Expecting `ECCW(0x02, 0x84, 1)` (Lowest Power State entry) to suppress the
  EC's 10-minute pulse: it does not (19.2 min test still stopped `cxsd` at
  603.0 s with level-low GPIO 66). It is sent anyway, because it is what
  turns the side LED off during sleep.
- Masking the ADSP glink interrupt (`ipcc` hwirq `0x30000`, with
  `IRQ_DISABLE_UNLAZY`) from syscore suspend to stop the battery messages
  from ending the sleep. It works as far as sleep goes (60 min unbroken on
  the charger, `cxsd` 99.8 %), but charging drops to about 3 W while asleep
  (17–30 W otherwise), and on battery it would hide the percent steps that
  let userspace see a critically low battery.
- s2idle instead of `deep`, to absorb the EC's 10-minute pulse without a
  full resume. It works with three changes in an experimental build of the
  module: arm CNTV far in the future at every `CPU_PM_ENTER` (as `cntv_arm`
  does); rewrite the PDC banks in `suspend_noirq` and again at every
  `CPU_PM_ENTER`, because syscore callbacks do not run for s2idle; and
  request the EC line with `IRQF_NO_SUSPEND` and no wake arming, so the pulse
  only breaks CX collapse and the level-high lid line decides the wake-up.
  Over 2.5 h on battery: `cxsd` 99.6 %, EC pulses absorbed, lid-open wake
  fine, but 188 mW against 199 mW for `deep` with the 3 s holdoff. About
  10 mW, close to the noise of one run each, and it came with an unexplained
  wake-up every 1273–1274 s attributed to `pmic_pwrkey`. So the ~185 mW floor
  with lid-open wake enabled is not the cost of the full resume. Not adopted.
- Reading the EC thermal values (`ECCR(0x05, 1)` and `ECCR(0x05, 2)`, what
  Windows does after event `0xFB`) before sleep, in case the pulse was an
  unacknowledged thermal notification: the wake-up still came at 607 s. The
  DSDT has no command that turns the pulse off.

## Credits

- [justririll/x1e-sleep](https://github.com/justririll/x1e-sleep) — the ADSP
  standby message and the AOSD block, both as modules, and most of the map of
  what blocks CX collapse on X1E.
- [n1c0la84/book4-edge-linux](https://github.com/n1c0la84/book4-edge-linux),
  `docs/power.md` — why s2idle does not collapse at EL1 and that `deep` does.
