// SPDX-License-Identifier: GPL-2.0-only
/*
 * Wake-up workarounds for the ASUS Zenbook A14 (X1P42100) in mem_sleep=deep.
 *
 * 1. PDC wake-enable placement. qcom-pdc matches this SoC as
 *    qcom,x1e80100-pdc and applies the X1E IRQ_ENABLE_BANK remap, but this
 *    PDC stores the banks where they are written. The wake-enable bit of
 *    every GPIO therefore lands two banks low, and no GPIO interrupt can wake
 *    the SoC once CX has collapsed. Just before the system suspends (syscore,
 *    after the IRQ core has armed the wake IRQs), rewrite the GPIO part of
 *    the banks so that exactly the wake-armed PDC GPIO pins are enabled in
 *    their real position, and restore the banks on resume so the driver's
 *    own read-modify-write state is untouched.
 *
 * 2. Lid-open wake. On X1P42100 an edge on a GPIO is only latched by the PDC
 *    while the SoC sleeps and never reaches the GIC as an interrupt, so an
 *    edge-type lid IRQ cannot wake the laptop; a level does. Opening the lid
 *    while the EC is in Modern Standby makes the EC pulse GPIO 66 (ec,
 *    IRQ_TYPE_EDGE_FALLING, PDC pin 142), which breaks CX collapse. GPIO 92 (lid,
 *    IRQ_TYPE_LEVEL_HIGH, PDC pin 138) stays high once open so the GIC returns
 *    from PSCI to Linux immediately once CX is back up. Both IRQs are enabled
 *    only across suspend and only when the lid is closed.
 *
 * 3. Test aid, off by default: the RTC alarm belongs to the firmware
 *    (qcom,no-alarm), so rtcwake cannot end a suspend. Writing N to the
 *    wake_after_secs parameter arms the EL1 virtual timer for N seconds at
 *    the last step before PSCI SYSTEM_SUSPEND, which makes the hypervisor
 *    return from it. Such a wake-up records no wake IRQ.
 *
 * syscore and CPU PM callbacks are what make this deep-only: neither part 1
 * nor part 3 does anything for s2idle.
 */
#include <linux/atomic.h>
#include <linux/bits.h>
#include <linux/cpu_pm.h>
#include <linux/delay.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/irq.h>
#include <linux/irqnr.h>
#include <linux/mod_devicetable.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/of_address.h>
#include <linux/platform_device.h>
#include <linux/pm.h>
#include <linux/pm_wakeup.h>
#include <linux/string.h>
#include <linux/syscore_ops.h>
#include <asm/arch_timer.h>
#include <asm/sysreg.h>

#define IRQ_ENABLE_BANK		0x10
#define IRQ_CFG			0x110
#define IRQ_CFG_GPIO_STATUS	BIT(4)	/* v3.0 layout */
#define PDC_VERSION_REG		0x1000
#define IRQ_PARAM_REG		0x100c
#define PDC_VERSION_3_0		0x030000
#define PDC_VERSION_3_2		0x030200
#define NBANKS			6

static void __iomem *base;
static unsigned int num_spis;
static u32 saved[NBANKS];
static u32 applied[NBANKS];
static unsigned int cycles;

static unsigned int wake_after_secs;
module_param(wake_after_secs, uint, 0644);
MODULE_PARM_DESC(wake_after_secs, "Test aid: leave deep sleep by itself after this many seconds (0 = off)");
static bool suspending;
static bool timer_armed;

static void __iomem *bank_reg(unsigned int bank)
{
	return base + IRQ_ENABLE_BANK + 4 * bank;
}

/* Bits of @bank that belong to GPIO pins; direct SPIs are left alone. */
static u32 gpio_mask(unsigned int bank)
{
	unsigned int first = bank * 32;

	if (first + 32 <= num_spis)
		return 0;
	if (first >= num_spis)
		return ~0U;
	return ~0U << (num_spis - first);
}

static int pdcfix_suspend(void *data)
{
	unsigned int nr = irq_get_nr_irqs();
	u32 want[NBANKS] = {};
	unsigned int irq, i;

	for (irq = 0; irq < nr; irq++) {
		struct irq_data *d = irq_get_irq_data(irq);

		if (!d || !irqd_is_wakeup_set(d) || irqd_irq_disabled(d))
			continue;

		for (; d; d = d->parent_data) {
			if (!d->chip || !d->chip->name || strcmp(d->chip->name, "PDC"))
				continue;
			if (d->hwirq >= num_spis && d->hwirq < 32 * NBANKS) {
				void __iomem *cfg = base + IRQ_CFG + 4 * d->hwirq;

				want[d->hwirq / 32] |= BIT(d->hwirq % 32);
				/* Drop an event latched before this suspend. */
				writel_relaxed(readl_relaxed(cfg) & ~IRQ_CFG_GPIO_STATUS, cfg);
			}
			break;
		}
	}

	for (i = 0; i < NBANKS; i++) {
		u32 mask = gpio_mask(i);

		saved[i] = readl_relaxed(bank_reg(i));
		applied[i] = (saved[i] & ~mask) | want[i];
		if (mask)
			writel_relaxed(applied[i], bank_reg(i));
	}
	cycles++;
	suspending = true;
	return 0;
}

static void pdcfix_resume(void *data)
{
	unsigned int i;

	suspending = false;
	for (i = 0; i < NBANKS; i++)
		if (gpio_mask(i))
			writel_relaxed(saved[i], bank_reg(i));
}

/*
 * CPU PM runs after timekeeping has shut the clock event device down, so
 * this is the last writer of the timer before the firmware call.
 */
static int a14_cpu_pm(struct notifier_block *nb, unsigned long action, void *v)
{
	switch (action) {
	case CPU_PM_ENTER:
		if (!suspending || !wake_after_secs)
			break;
		if (read_sysreg(cntv_ctl_el0) & ARCH_TIMER_CTRL_ENABLE)
			break;
		write_sysreg(read_sysreg(cntvct_el0) +
			     (u64)wake_after_secs * arch_timer_get_cntfrq(),
			     cntv_cval_el0);
		write_sysreg(ARCH_TIMER_CTRL_ENABLE, cntv_ctl_el0);
		isb();
		timer_armed = true;
		break;
	case CPU_PM_ENTER_FAILED:
	case CPU_PM_EXIT:
		if (timer_armed) {
			write_sysreg(0, cntv_ctl_el0);
			isb();
			timer_armed = false;
		}
		break;
	}
	return NOTIFY_OK;
}

static struct notifier_block a14_cpu_pm_nb = { .notifier_call = a14_cpu_pm };

static const struct syscore_ops pdcfix_ops = {
	.suspend = pdcfix_suspend,
	.resume = pdcfix_resume,
};

static struct syscore pdcfix_syscore = {
	.ops = &pdcfix_ops,
};

struct wake_line {
	struct device *dev;
	int irq;
	bool enabled;
	bool armed;
	bool fired;
	atomic_t active;
};

struct lidwake {
	struct wake_line lid;
	struct wake_line ec;
};

static irqreturn_t wakeline_isr(int irq, void *data)
{
	struct wake_line *wl = data;

	/* Level IRQ: disable on first fire so it does not storm. */
	if (atomic_xchg(&wl->active, 0))
		disable_irq_nosync(irq);
	wl->fired = true;
	if (wl->armed)
		pm_wakeup_event(wl->dev, 0);
	return IRQ_HANDLED;
}

static bool wakeline_arm(struct wake_line *wl)
{
	wl->enabled = false;
	wl->armed = false;
	wl->fired = false;
	if (wl->irq <= 0)
		return false;

	atomic_set(&wl->active, 1);
	enable_irq(wl->irq);
	wl->enabled = true;
	usleep_range(2000, 3000);
	synchronize_irq(wl->irq);
	if (wl->fired)
		return false;

	wl->armed = true;
	enable_irq_wake(wl->irq);
	return true;
}

static void wakeline_disarm(struct wake_line *wl)
{
	if (!wl->enabled)
		return;
	if (wl->armed) {
		disable_irq_wake(wl->irq);
		wl->armed = false;
	}
	if (atomic_xchg(&wl->active, 0))
		disable_irq(wl->irq);
	else
		synchronize_irq(wl->irq);
	wl->enabled = false;
}

static int lidwake_suspend(struct device *dev)
{
	struct lidwake *lw = dev_get_drvdata(dev);

	if (!device_may_wakeup(dev))
		return 0;

	/* With the lid open, lid fires immediately; skip arming both lines. */
	if (!wakeline_arm(&lw->lid))
		return 0;

	/* Drain a single stale edge (e.g. from lid close) before arming ec. */
	if (!wakeline_arm(&lw->ec)) {
		wakeline_disarm(&lw->ec);
		wakeline_arm(&lw->ec);
	}
	return 0;
}

static int lidwake_resume(struct device *dev)
{
	struct lidwake *lw = dev_get_drvdata(dev);

	if (!device_may_wakeup(dev))
		return 0;

	wakeline_disarm(&lw->ec);
	wakeline_disarm(&lw->lid);
	return 0;
}

static DEFINE_SIMPLE_DEV_PM_OPS(lidwake_pm_ops, lidwake_suspend, lidwake_resume);

static int lidwake_probe(struct platform_device *pdev)
{
	struct lidwake *lw;
	int ret;

	lw = devm_kzalloc(&pdev->dev, sizeof(*lw), GFP_KERNEL);
	if (!lw)
		return -ENOMEM;

	lw->lid.dev = &pdev->dev;
	lw->lid.irq = platform_get_irq_byname(pdev, "lid");
	if (lw->lid.irq < 0)
		return lw->lid.irq;

	lw->ec.dev = &pdev->dev;
	lw->ec.irq = platform_get_irq_byname(pdev, "ec");
	if (lw->ec.irq < 0)
		return lw->ec.irq;

	ret = devm_request_irq(&pdev->dev, lw->lid.irq, wakeline_isr, IRQF_NO_AUTOEN,
			       "lid open", &lw->lid);
	if (ret)
		return ret;

	ret = devm_request_irq(&pdev->dev, lw->ec.irq, wakeline_isr, IRQF_NO_AUTOEN,
			       "ec wake", &lw->ec);
	if (ret)
		return ret;

	platform_set_drvdata(pdev, lw);
	return devm_device_init_wakeup(&pdev->dev);
}

static const struct of_device_id lidwake_of_match[] = {
	{ .compatible = "asus,zenbook-a14-lid-wake" },
	{ }
};
MODULE_DEVICE_TABLE(of, lidwake_of_match);

static struct platform_driver lidwake_driver = {
	.probe = lidwake_probe,
	.driver = {
		.name = "a14-lid-wake",
		.of_match_table = lidwake_of_match,
		.pm = pm_sleep_ptr(&lidwake_pm_ops),
	},
};

static int __init a14_wake_init(void)
{
	struct device_node *np;
	u32 version;
	int ret;

	if (!of_machine_is_compatible("qcom,x1p42100"))
		return -ENODEV;

	np = of_find_compatible_node(NULL, NULL, "qcom,x1e80100-pdc");
	if (!np)
		return -ENODEV;
	base = of_iomap(np, 0);
	of_node_put(np);
	if (!base)
		return -ENOMEM;

	/* Only the v3.0 register layout is known to behave this way. */
	version = readl_relaxed(base + PDC_VERSION_REG);
	if (version < PDC_VERSION_3_0 || version >= PDC_VERSION_3_2) {
		iounmap(base);
		return -ENODEV;
	}
	num_spis = readl_relaxed(base + IRQ_PARAM_REG) & 0xff;

	ret = platform_driver_register(&lidwake_driver);
	if (ret) {
		iounmap(base);
		return ret;
	}
	ret = cpu_pm_register_notifier(&a14_cpu_pm_nb);
	if (ret) {
		platform_driver_unregister(&lidwake_driver);
		iounmap(base);
		return ret;
	}
	register_syscore(&pdcfix_syscore);
	pr_info("a14_pdc_wake_fix: PDC %#x, GPIO pins start at %u\n", version, num_spis);
	return 0;
}

static void __exit a14_wake_exit(void)
{
	unregister_syscore(&pdcfix_syscore);
	cpu_pm_unregister_notifier(&a14_cpu_pm_nb);
	platform_driver_unregister(&lidwake_driver);
	pr_info("a14_pdc_wake_fix: %u suspends; last banks %08x %08x %08x %08x %08x %08x -> %08x %08x %08x %08x %08x %08x\n",
		cycles, saved[0], saved[1], saved[2], saved[3], saved[4], saved[5],
		applied[0], applied[1], applied[2], applied[3], applied[4], applied[5]);
	iounmap(base);
}

module_init(a14_wake_init);
module_exit(a14_wake_exit);
MODULE_DESCRIPTION("Zenbook A14 (X1P42100): PDC GPIO wake-enable placement and lid-open wake");
MODULE_LICENSE("GPL");
