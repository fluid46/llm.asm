# Build the PSP capture kprobe module against the running kernel.
#
#   make            # builds pspc.ko in this directory
#   sudo insmod pspc.ko
#   dmesg | grep pspc
#
# Run on the BC-250 (needs the kernel headers under /lib/modules/$(uname -r)/build).

KVER ?= $(shell uname -r)
KDIR ?= /lib/modules/$(KVER)/build
# This board's kernel is clang-built; LLVM=1 selects the matching toolchain.
LLVM ?= 1

obj-m := pspc.o

all:
	$(MAKE) -C $(KDIR) M=$(CURDIR) LLVM=$(LLVM) modules

clean:
	$(MAKE) -C $(KDIR) M=$(CURDIR) LLVM=$(LLVM) clean
