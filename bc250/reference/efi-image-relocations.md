# The EFI image has no base relocations (2026-12-10)

Prompted by the nine `absolute section-crossing relocation` assembler warnings that the
clean build reports. They are not cosmetic; this is what they mean.

## What the header says

```
PE32+  magic 0x20b
ImageBase        0x180000000
Data directory 5 (base relocations)  RVA = 0x0
size             133632 bytes
```

**There is no `.reloc` data directory at all.** Every absolute address in the image is
resolved at link time against `ImageBase = 0x180000000`, so the image is *not*
position-independent: it works only if the UEFI loader places it at that address.

## Why this has not been a problem

The image has booted successfully many times on this board (markers `0xf000`, `0x8fa`,
`0xe0d` across a dozen cycles), so the firmware evidently honours the preferred base. The
nine warnings are the same phenomenon at object level: nasm resolving cross-section
absolute addresses because the final layout is fixed.

## Where it would bite

- A loader that insists on relocating (some UEFI implementations relocate unconditionally,
  and will refuse or corrupt an image with no reloc table).
- Chainloading through something that maps images at its own base.
- Any future change that raises the image above the memory the firmware gives it.

## Action

None now: the evidence is that it boots. But it belongs in the record because "we build a
non-relocatable PE32+" is a real constraint on how the image may be launched - and it is
the reason the QEMU+OVMF path in `plans/2026-12-10-efi-under-linux.md` must be validated
by an actual boot rather than assumed to work, since OVMF's loader behaviour is not
guaranteed to match this board's firmware.

## Are the nine warnings dangerous? No — checked 2026-12-10

The build reports exactly two kinds:

| warning | count | verdict |
|---|---|---|
| `reloc-abs-qword` (64-bit absolute) | 5 | **legitimate.** `ImageBase = 0x180000000` is above 4 GiB, so absolute references to labels *must* be 64-bit. These are the ones doing it correctly |
| `reloc-rel-dword` (32-bit PC-relative) | 4 | **legitimate.** A PC-relative displacement is position-independent by construction; its width does not depend on where the image lands |

A check of the objects for relocation types confirms there is **no 32-bit absolute
relocation** anywhere (`R_X86_64_PC32` and `R_X86_64_64` only). That matters because a
32-bit absolute reference would silently truncate an address above 4 GiB — this image
avoids exactly that.

So the warnings are the *correct* handling of a high ImageBase, not a defect. The only
real risk remains the one already stated: the loader must honour the preferred base, since
there is no `.reloc` table to fix things up if it does not.
