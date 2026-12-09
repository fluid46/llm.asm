# 00-engine/kernels/gfx1013/Makefile — native AMDGPU (gfx1013) kernel pack
#
# Toolchain: LLVM's AMDGPU assembler (`llvm-mc`) is the AMDGPU analogue of the
# NASM/SASS toolchain used for SM86. The kernels are hand-written AMDGPU ISA
# (kernels_gfx1013.s); no HIP, no compiler intrinsics, no ROCm at runtime.
#
#   make            -> build/kernels_gfx1013.img + .inc + .json
#   make verify     -> disassemble and assert each kernel ends in s_endpgm
#   make clean

# Distro packages often install only the versioned binaries (llvm-mc-18,
# ld.lld-18, llvm-objdump-18). Probe unversioned first, then the newest numbered
# one, so `make` works on a stock Ubuntu runner without wrapping the toolchain.
pick = $(firstword $(foreach c,$(1),$(if $(shell command -v $(c) 2>/dev/null),$(c))))
LLVM_MC   ?= $(call pick,llvm-mc,llvm-mc-20,llvm-mc-19,llvm-mc-18,llvm-mc-17)
LD_LLD    ?= $(call pick,ld.lld,ld.lld-20,ld.lld-19,ld.lld-18,ld.lld-17)
OBJDUMP   ?= $(call pick,llvm-objdump,llvm-objdump-20,llvm-objdump-19,llvm-objdump-18,llvm-objdump-17)
PYTHON    ?= python3
TRIPLE    ?= amdgcn-amd-amdhsa
MCPU      ?= gfx1013
BUILD     ?= build

SRC       := kernels_gfx1013.s
OBJ       := $(BUILD)/kernels_gfx1013.o
HSACO     := $(BUILD)/kernels_gfx1013.hsaco
IMG       := $(BUILD)/kernels_gfx1013.img
INC       := $(BUILD)/kernels_gfx1013.inc
JSON      := $(BUILD)/kernels_gfx1013.json

.PHONY: all verify clean

all: $(IMG) $(INC) $(JSON)

$(BUILD):
	mkdir -p $(BUILD)

$(OBJ): $(SRC) | $(BUILD)
	$(LLVM_MC) -triple $(TRIPLE) -mcpu=$(MCPU) -filetype=obj $< -o $@

$(HSACO): $(OBJ)
	$(LD_LLD) -shared --no-undefined $< -o $@

$(IMG): $(HSACO) pack.py
	$(PYTHON) pack.py --in $(HSACO) --outdir $(BUILD) --dump

$(INC) $(JSON): $(IMG)

verify: $(IMG)
	$(PYTHON) verify.py --obj $(HSACO) --json $(JSON) --img $(IMG)

clean:
	rm -rf $(BUILD)