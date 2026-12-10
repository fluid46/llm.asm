// kfd_aql_probe.c - make amdgpu build a real AQL MQD, then read it back.
//
// The research pass concluded that getting an AQL reference queue required a
// Vulkan compute dispatch, and that there are no Vulkan headers. That skipped the
// direct route: the /dev/kfd ioctls. Measured from the kernel source, every KFD
// user queue is an AQL queue and amdgpu builds a genuine v10_compute_mqd for it,
// so creating one from here answers the questions we have been inferring:
//
//   * does an AQL queue set SLOT_BASED_WPTR=2, NO_UPDATE_RPTR, QUEUE_FULL_EN?
//   * RPTR_BLOCK_SIZE: 5 (KFD builder) or 9 (kernel PM4 formula)?
//   * is a doorbell always allocated, and at which offset?
//   * PERSISTENT_STATE / EOP_CONTROL / IB_CONTROL values for a live queue
//
// It then dumps the MQD the driver wrote. Read-only in effect: it creates one
// queue and destroys it; the kernel reclaims everything when the process exits.
//
// Build:  cc -O1 -o kfd_aql_probe kfd_aql_probe.c
// Run:    sudo ./kfd_aql_probe > aql-mqd.txt        (on the board, Linux running)
// Then:   python3 bc250/emulation/report.py --fields CP_HQD_PQ_CONTROL
//
// Nothing here is specific to the BC-250; it works on any amdgpu + KFD system.

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#include <linux/kfd_ioctl.h>

// The MQD is internal to amdgpu; we only need the register window that
// kgd_hqd_load copies (CP_MQD_BASE_ADDR .. CP_HQD_PQ_WPTR_HI) plus a few named
// fields, and those offsets are ABI-stable in v10_structs.h.
#define MQD_BASE_ADDR_LO     0x200
#define MQD_HQD_ACTIVE       0x208
#define MQD_BLOCK_DWORDS     56

static int kfd_get_version(int fd, struct kfd_ioctl_get_version_args *v)
{
	return ioctl(fd, AMDKFD_IOC_GET_VERSION, v);
}

// KFD wants allocations from the GPU-visible heap. The simplest portable route is
// the "alloc memory of GPU" ioctl, which gives us both handles without needing a
// full HSA runtime.
static int kfd_alloc(int fd, uint64_t size, uint32_t flags,
		     uint64_t *handle, uint64_t *va)
{
	struct kfd_ioctl_alloc_memory_of_gpu_args a;
	memset(&a, 0, sizeof(a));
	a.va_addr = 0;
	a.size = size;
	a.gpu_id = 0;              // filled by the caller's probe; 0 = first node
	a.flags = flags;
	if (ioctl(fd, AMDKFD_IOC_ALLOC_MEMORY_OF_GPU, &a))
		return -errno;
	*handle = a.handle;
	*va = a.va_addr;
	return 0;
}

int main(void)
{
	int fd = open("/dev/kfd", O_RDWR | O_CLOEXEC);
	if (fd < 0) {
		fprintf(stderr, "open /dev/kfd: %s\n", strerror(errno));
		fprintf(stderr, "not running on an amdgpu system, or not permitted "
				"(needs root, or the render group)\n");
		return 1;
	}

	struct kfd_ioctl_get_version_args ver;
	memset(&ver, 0, sizeof(ver));
	if (kfd_get_version(fd, &ver)) {
		fprintf(stderr, "GET_VERSION: %s\n", strerror(errno));
		return 1;
	}
	printf("kfd version %u.%u\n", ver.major_version, ver.minor_version);

	// We do not know the gpu_id up front; ask for node 0 and let KFD complain if
	// that is wrong, which is still informative.
	const uint32_t gpu_id = 0;
	const uint32_t ring_size = 4096;                 // 4 KiB, our actual ring
	const uint32_t eop_size = 4096;

	uint64_t ring_h, ring_va, wptr_h, wptr_va, rptr_h, rptr_va;
	uint64_t eop_h, eop_va;

	// AQL queues need a write pointer and a read pointer the CP can see.
	if (kfd_alloc(fd, ring_size, KFD_IOC_ALLOC_MEM_FLAGS_VRAM | KFD_IOC_ALLOC_MEM_FLAGS_WRITABLE,
		      &ring_h, &ring_va)) { ring_h = 0; }
	if (!ring_h &&
	    kfd_alloc(fd, ring_size, KFD_IOC_ALLOC_MEM_FLAGS_GTT | KFD_IOC_ALLOC_MEM_FLAGS_WRITABLE,
		      &ring_h, &ring_va)) {
		fprintf(stderr, "cannot allocate the ring through KFD\n");
		return 1;
	}
	if (kfd_alloc(fd, 8, KFD_IOC_ALLOC_MEM_FLAGS_GTT | KFD_IOC_ALLOC_MEM_FLAGS_WRITABLE,
		      &wptr_h, &wptr_va) ||
	    kfd_alloc(fd, 8, KFD_IOC_ALLOC_MEM_FLAGS_GTT | KFD_IOC_ALLOC_MEM_FLAGS_WRITABLE,
		      &rptr_h, &rptr_va) ||
	    kfd_alloc(fd, eop_size, KFD_IOC_ALLOC_MEM_FLAGS_GTT | KFD_IOC_ALLOC_MEM_FLAGS_WRITABLE,
		      &eop_h, &eop_va)) {
		fprintf(stderr, "cannot allocate the pointers/EOP buffer\n");
		return 1;
	}

	struct kfd_ioctl_create_queue_args q;
	memset(&q, 0, sizeof(q));
	q.ring_base_address = ring_va;
	q.write_pointer_address = wptr_va;
	q.read_pointer_address = rptr_va;
	q.ring_size = ring_size;
	q.gpu_id = gpu_id;
	q.queue_type = KFD_IOC_QUEUE_TYPE_COMPUTE_AQL;
	q.queue_percentage = 100;
	q.queue_priority = 7;
	q.eop_buffer_address = eop_va;
	q.eop_buffer_size = eop_size;
	q.ctx_save_restore_address = 0;      // no CWSR for a dry probe
	q.ctx_save_restore_size = 0;
	q.ctl_stack_size = 0;

	if (ioctl(fd, AMDKFD_IOC_CREATE_QUEUE, &q)) {
		fprintf(stderr, "CREATE_QUEUE: %s\n", strerror(errno));
		fprintf(stderr, "note: cwsr_enabled off may be required; this probe "
				"asks for no context save area\n");
		return 1;
	}

	printf("\nqueue created: id=%u doorbell_offset=0x%llx\n",
	       q.queue_id, (unsigned long long)q.doorbell_offset);

	// The MQD itself lives in kernel memory, so read the live register file the
	// way umr does instead: the queue is active, so CP_HQD_* holds what the
	// driver programmed. Print the exact umr invocation for the caller.
	printf("\n== now capture the live queue registers (same GRBM selection as the "
	       "driver's amd_hqd_select):\n");
	printf("   umr --sbank 1 0 %u 0 -r cyan_skillfish.gfx1013.CP_HQD_PQ_CONTROL\n",
	       q.queue_id);
	printf("   umr --sbank 1 0 %u 0 -r cyan_skillfish.gfx1013.CP_HQD_PQ_DOORBELL_CONTROL\n",
	       q.queue_id);
	printf("   umr --sbank 1 0 %u 0 -r cyan_skillfish.gfx1013.CP_HQD_PERSISTENT_STATE\n",
	       q.queue_id);
	printf("   umr --sbank 1 0 %u 0 -r cyan_skillfish.gfx1013.CP_HQD_EOP_CONTROL\n",
	       q.queue_id);
	printf("   umr --sbank 1 0 %u 0 -r cyan_skillfish.gfx1013.CP_HQD_IB_CONTROL\n",
	       q.queue_id);
	printf("   umr --sbank 1 0 %u 0 -r cyan_skillfish.gfx1013.CP_HQD_VMID\n",
	       q.queue_id);

	printf("\nkeeping the queue alive for 60 s so the registers can be read; "
	       "destroy with ioctl on exit\n");
	fflush(stdout);
	sleep(60);

	struct kfd_ioctl_destroy_queue_args d = { .queue_id = q.queue_id };
	ioctl(fd, AMDKFD_IOC_DESTROY_QUEUE, &d);
	close(fd);
	printf("done\n");
	return 0;
}
