// SPDX-License-Identifier: GPL-2.0
/*
 * pspc - capture amdgpu PSP state and command stream on the BC-250.
 *
 * Two things, both zero-risk when loaded on a running system:
 *
 *  1. On load, dump the firmware the driver actually loaded: load_type,
 *     psp.toc / psp.sos (whether a TOC/SOS exists at all), the TMR address, and
 *     every adev->firmware.ucode[] entry (id, size, mc_addr). That is the exact
 *     input side of the GFX_CMD_ID_LOAD_IP_FW stream, in enum order.
 *  2. Arm a kprobe on psp_cmd_submit_buf (the single funnel for every GPCOM
 *     command) so a boot-time capture can record the real command sequence.
 *
 * The handler only reads kernel-owned memory and pr_info's. Offsets are from
 * this kernel's BTF; see the README for the pahole commands.
 *
 * TRIGGERING: the probe must be armed before amdgpu's hw_init. A driver rebind
 * hangs this board (akandr `logs/rebind-recovery-2026-09-15/`), so the module
 * must load ahead of amdgpu (initramfs). Loading it on a running system arms the
 * probe but captures nothing - safe.
 */
#include <linux/module.h>
#include <linux/kprobes.h>
#include <linux/kernel.h>
#include <linux/types.h>
#include <linux/pci.h>

#define PSP_CMD_ID_OFF      8
#define PSP_CMD_PAYLOAD_OFF 28

/* --- BTF offsets (pahole -C <struct> /sys/kernel/btf/amdgpu) --- */
#define ADEV_DDEV_OFF       32    /* amdgpu_device.ddev (drvdata points here) */
#define ADEV_FIRMWARE_OFF   253080
#define ADEV_PSP_OFF        256680
#define FW_UCODE_OFF        0
#define FW_UCODE_STRIDE     48
#define FW_UCODE_COUNT      73
#define FW_LOAD_TYPE_OFF    3504
#define FW_MAX_UCODES_OFF   3524
#define FWI_ID_OFF          0
#define FWI_FW_OFF          8
#define FWI_MC_ADDR_OFF     16
#define FWI_UCODE_SIZE_OFF  32
#define PSP_SOS_SIZE_OFF    136   /* psp_context.sos  + psp_bin_desc.size_bytes */
#define PSP_SOS_ADDR_OFF    144   /* psp_context.sos  + psp_bin_desc.start_addr */
#define PSP_TOC_SIZE_OFF    160   /* psp_context.toc  + psp_bin_desc.size_bytes */
#define PSP_TOC_ADDR_OFF    168   /* psp_context.toc  + psp_bin_desc.start_addr */
#define PSP_TMR_MC_OFF      400
#define PSP_CMD_BUF_OFF     472

static struct kprobe kp;

/*
 * BC-250 kernel 7.3.6 enum AMDGPU_UCODE_ID values (from BTF; they differ from
 * older upstream, e.g. RLC_G is 50 here, not 48):
 *   pahole -C AMDGPU_UCODE_ID /sys/kernel/btf/amdgpu
 */
static const char *ucode_name(u32 id)
{
	switch (id) {
	case 1:  return "SDMA0";
	case 2:  return "SDMA1";
	case 12: return "CP_CE";
	case 13: return "CP_PFP";
	case 14: return "CP_ME";
	case 26: return "CP_MEC1";
	case 27: return "CP_MEC1_JT";
	case 28: return "CP_MEC2";
	case 29: return "CP_MEC2_JT";
	case 44: return "RLC_IRAM";
	case 45: return "RLC_DRAM";
	case 48: return "RLC_P";
	case 49: return "RLC_V";
	case 50: return "RLC_G";
	case 51: return "STORAGE";
	case 52: return "SMC";
	default: return "?";
	}
}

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

static void pspc_dump_fw(void)
{
	struct pci_dev *pdev;
	void *ddev;
	char *adev, *fw, *psp;
	unsigned int max, i;

	pdev = pci_get_device(0x1002, 0x13fe, NULL);
	if (!pdev) {
		pr_info("pspc: no 1002:13fe device\n");
		return;
	}
	ddev = pci_get_drvdata(pdev);      /* amdgpu sets drvdata = drm_device */
	if (!ddev) {
		pr_info("pspc: no drm_device on the device\n");
		pci_dev_put(pdev);
		return;
	}
	adev = (char *)ddev - ADEV_DDEV_OFF;   /* ddev = &adev->ddev */
	if (*(void **)(adev + 8) != pdev) {
		pr_info("pspc: adev sanity failed (pdev %px vs %px)\n",
			*(void **)(adev + 8), pdev);
		pci_dev_put(pdev);
		return;
	}

	psp = adev + ADEV_PSP_OFF;
	pr_info("pspc: adev=%px psp=%px\n", adev, psp);
	pr_info("pspc: psp sos size=%u addr=%px | toc size=%u addr=%px\n",
		*(u32 *)(psp + PSP_SOS_SIZE_OFF),
		*(void **)(psp + PSP_SOS_ADDR_OFF),
		*(u32 *)(psp + PSP_TOC_SIZE_OFF),
		*(void **)(psp + PSP_TOC_ADDR_OFF));
	pr_info("pspc: psp tmr_mc_addr=%#llx cmd_buf_mem=%px\n",
		*(u64 *)(psp + PSP_TMR_MC_OFF),
		*(void **)(psp + PSP_CMD_BUF_OFF));

	fw = adev + ADEV_FIRMWARE_OFF;
	max = *(unsigned int *)(fw + FW_MAX_UCODES_OFF);
	pr_info("pspc: firmware.load_type=%d max_ucodes=%u\n",
		*(int *)(fw + FW_LOAD_TYPE_OFF), max);
	if (max > FW_UCODE_COUNT)
		max = FW_UCODE_COUNT;

	for (i = 0; i < max; i++) {
		char *e = fw + FW_UCODE_OFF + (i * FW_UCODE_STRIDE);
		u32 id = *(u32 *)(e + FWI_ID_OFF);
		void *fwp = *(void **)(e + FWI_FW_OFF);
		u64 mc = *(u64 *)(e + FWI_MC_ADDR_OFF);
		u32 sz = *(u32 *)(e + FWI_UCODE_SIZE_OFF);

		if (!fwp && !sz)
			continue;
		pr_info("pspc: ucode[%u] id=%u(%s) fw=%px size=%u mc=%#llx\n",
			i, id, ucode_name(id), fwp, sz, mc);
	}
	pci_dev_put(pdev);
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
	pspc_dump_fw();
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
MODULE_DESCRIPTION("Capture amdgpu PSP state and commands (BC-250)");
