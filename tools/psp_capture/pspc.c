// SPDX-License-Identifier: GPL-2.0
/*
 * pspc - capture amdgpu's PSP command stream on the BC-250.
 *
 * psp_cmd_submit_buf(psp, ucode, cmd, fence) is the single funnel every GPCOM
 * command passes through. A kprobe on its entry dumps the command id and the
 * first payload dwords, so the exact sequence the working kernel sends can be
 * compared against the bare-metal bring-up.
 *
 * The handler only reads the (kernel-owned) cmd buffer and pr_info's; it does no
 * MMIO and takes no locks. Output lands in dmesg:
 *
 *   pspc: cmd=0x5 payload=...        SETUP_TMR
 *   pspc: cmd=0x6 payload=...        LOAD_IP_FW   (payload dword 3 = fw_type)
 *   pspc: cmd=0x20 payload=...       LOAD_TOC
 *   pspc: cmd=0x21 payload=...       AUTOLOAD_RLC
 *
 * Referencing:
 *   struct psp_gfx_cmd_resp: cmd_id at +8, cmd union at +28, resp at +864.
 *   cmd_setup_tmr  @+28 = lo, hi, size, bitfield, sys_lo, sys_hi.
 *   cmd_load_ip_fw @+28 = lo, hi, size, fw_type.
 *
 * TRIGGERING (read this):
 *   The probe must be armed before amdgpu runs its hw_init. On this board a
 *   driver rebind is NOT an option - every bind hangs the host and needs a
 *   power cycle (see the akandr `logs/rebind-recovery-2026-09-15/`). amdgpu is
 *   an early-KMS initramfs module here, so to capture a boot add `pspc` to
 *   MODULES in /etc/mkinitcpio.conf and regenerate the initramfs (or otherwise
 *   arrange for this module to load first).
 *
 *   Loading it on an already-initialised system (as done to validate it) arms
 *   the probe but captures nothing, which is the safe default.
 */
#include <linux/module.h>
#include <linux/kprobes.h>
#include <linux/kernel.h>
#include <linux/types.h>

#define PSP_CMD_ID_OFF      8
#define PSP_CMD_PAYLOAD_OFF 28

static struct kprobe kp;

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

static int __init pspc_init(void)
{
	kp.symbol_name = "psp_cmd_submit_buf";
	kp.pre_handler = pspc_pre;
	if (register_kprobe(&kp) < 0) {
		pr_err("pspc: register_kprobe(psp_cmd_submit_buf) failed\n");
		return -ENOENT;
	}
	pr_info("pspc: armed on psp_cmd_submit_buf (cmd at %%rdx)\n");
	return 0;
}

static void __exit pspc_exit(void)
{
	unregister_kprobe(&kp);
	pr_info("pspc: disarmed\n");
}

module_init(pspc_init);
module_exit(pspc_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Capture amdgpu PSP commands (BC-250)");
