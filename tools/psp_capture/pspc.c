// SPDX-License-Identifier: GPL-2.0
/*
 * pspc - capture amdgpu's PSP command stream on the BC-250.
 *
 * psp_cmd_submit_buf(psp, ucode, cmd, fence) is the single funnel every GPCOM
 * command passes through. A kprobe on its entry dumps the command id and the
 * first payload dwords, so the exact sequence the working kernel sends can be
 * compared against the bare-metal bring-up.
 *
 * The symbol lives in amdgpu.ko, so the kprobe cannot be registered before
 * amdgpu exists. Instead this module registers a MODULE_STATE_COMING notifier,
 * which the kernel calls for amdgpu *before* its init runs (kernel/module/main.c
 * notifies COMING, then calls do_init_module) and after its symbols are in
 * kallsyms. That arms the probe before amdgpu probes the GPU.
 *
 * Safe use (no rebind, no initramfs edit):
 *   boot an entry with `modprobe.blacklist=amdgpu` (NOT module_blacklist, which
 *   blocks even an explicit modprobe);
 *   insmod pspc.ko;  modprobe amdgpu;  dmesg | grep pspc
 */
#include <linux/module.h>
#include <linux/kprobes.h>
#include <linux/kernel.h>
#include <linux/types.h>
#include <linux/pci.h>
#include <linux/notifier.h>
#include <linux/string.h>

#define PSP_CMD_ID_OFF      8
#define PSP_CMD_PAYLOAD_OFF 28

static struct kprobe kp;
static struct notifier_block pspc_nb;
static bool pspc_armed;

static int pspc_pre(struct kprobe *p, struct pt_regs *regs)
{
	void *cmd = (void *)regs->dx;   /* psp, ucode, cmd, fence */
	u32 id, p0, p1, p2, p3;

	if (!cmd)
		return 0;

	id = *(u32 *)((char *)cmd + PSP_CMD_ID_OFF);
	p0 = *(u32 *)((char *)cmd + PSP_CMD_PAYLOAD_OFF + 0);
	p1 = *(u32 *)((char *)cmd + PSP_CMD_PAYLOAD_OFF + 4);
	p2 = *(u32 *)((char *)cmd + PSP_CMD_PAYLOAD_OFF + 8);
	p3 = *(u32 *)((char *)cmd + PSP_CMD_PAYLOAD_OFF + 12);

	pr_info("pspc: cmd=0x%x payload=%08x %08x %08x %08x\n",
		id, p0, p1, p2, p3);
	return 0;
}

static int pspc_arm(void)
{
	if (pspc_armed)
		return 0;
	if (register_kprobe(&kp) < 0)
		return -ENOENT;
	pspc_armed = true;
	pr_info("pspc: armed on %s (cmd at %%rdx)\n", kp.symbol_name);
	return 0;
}

/* amdgpu's symbols are in kallsyms by the time COMING fires, and its init
 * (which probes the GPU) runs after. */
static int pspc_module_notify(struct notifier_block *nb,
			      unsigned long val, void *data)
{
	struct module *m = data;

	if (val == MODULE_STATE_COMING && m && !strcmp(m->name, "amdgpu"))
		pspc_arm();
	return NOTIFY_OK;
}

static int __init pspc_init(void)
{
	kp.symbol_name = "psp_cmd_submit_buf";
	kp.pre_handler = pspc_pre;
	pspc_nb.notifier_call = pspc_module_notify;
	register_module_notifier(&pspc_nb);
	pr_info("pspc: waiting for the amdgpu module\n");
	/* If amdgpu is already loaded, arm now. */
	pspc_arm();
	return 0;
}

static void __exit pspc_exit(void)
{
	unregister_module_notifier(&pspc_nb);
	if (pspc_armed)
		unregister_kprobe(&kp);
	pr_info("pspc: disarmed\n");
}

module_init(pspc_init);
module_exit(pspc_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Capture amdgpu PSP commands (BC-250)");
