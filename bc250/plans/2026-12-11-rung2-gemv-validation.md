# Rung 2: prove one real kernel against a CPU reference (workqueue item 9)

Rung 1 is the M2 gate: *a* kernel dispatches and writes a value we read back. Rung 2 is
the first test that says the GPU computed something **correct**, using the kernel the
inference path actually depends on: `k_gemv_q8_0`.

Written now, host-only, so it is ready the moment M2 passes - and so the pass criteria
are fixed *before* seeing a result, which is the only way they mean anything.

## The kernel contract

`k_gemv_q8_0`: for a row of quantised weights and an fp32 vector, produce
`sum_k x[k] * dequant(w[k])`, where a q8_0 block is a 2-byte fp16 scale followed by 32
int8 values (34 bytes). Scaling is per block; accumulation is fp32.

## Reference implementation (host)

A ~40-line Python reference, no numpy needed:

```python
def dequant_row(row_bytes, K):
    out = []
    for b in range(K // 32):
        blk = row_bytes[b*34:(b+1)*34]
        scale = struct.unpack('<e', blk[:2])[0]      # fp16
        out += [scale * struct.unpack('b', blk[2+i:3+i])[0] for i in range(32)]
    return out

def gemv_ref(x, W_bytes, K):
    return [sum(xi * wi for xi, wi in zip(x, dequant_row(W_bytes[n*K//32*34:], K)))
            for n in range(N)]
```

Two implementation traps to avoid, both of which would make the reference itself wrong:
`struct.unpack('<e')` is fp16 and must not be treated as bf16; and the reference must
accumulate in **fp64** while the kernel accumulates in fp32, so the comparison tolerance
has to allow for that difference rather than hiding it.

## Inputs

- Deterministic: a fixed seed, printed with the result, so a failure is reproducible.
- `K = 256` (8 blocks) and `K = 1024` (32 blocks) - the second crosses the 64-wide
  iteration boundary in the kernel, which the first does not.
- `N = 8` rows: mid-sized, not a round number, so an off-by-one in row addressing shows.
- Values: int8 in `[-127, 127]`, fp16 scales near 1.0, `x` in `[-1, 1]`. Deliberately
  include one block whose scale is a power of two (exactly representable) and one that
  is not, so a scale-handling bug cannot hide behind exact arithmetic.

## Pass criteria, fixed in advance

- Every output within `1e-4` relative, or `1e-5` absolute for near-zero values.
  Justification: fp32 accumulation of 1024 terms with |terms| <= 127 has ~1e-5 relative
  error; 1e-4 leaves one decimal order of slack and no more.
- A deliberately broken variant (one block's scale forced to 0) **must** fail. If it
  passes, the harness is not measuring what it claims - run this check first.

## Harness

1. Build the q8_0 weights on the host, write them to the M2 buffer set alongside `x`.
2. Dispatch `k_gemv_q8_0` through the existing M2 path, read the result buffer back.
3. Compare per element, print a table of `computed / reference / rel_err`, and encode
   the verdict in a marker payload (`0x8f9`) as M2 already does: pass/fail plus the
   worst relative error as an integer in 1e-6 units.

## Failure triage, in order

1. **All outputs zero** - the kernel never ran (back to M2) or wrote elsewhere (check
   the completion signal, then the result VA).
2. **Correct shape, wrong scale** - the fp16 scale load or the block stride (34 bytes).
3. **First 32 elements right, rest wrong** - the `idx >> 5` block calculation.
4. **Last partial workgroup wrong** - the `K-1` clamp and the tail mask.
5. **Small, uniform error** - accumulation width; check whether the kernel is fp32
   throughout before suspecting the reference.

## Why this is worth writing before M2 passes

Because the criteria and the triage only stay honest if they are not chosen after seeing
the numbers. And because item 10's review found the kernels list-clean but never
executed: rung 2 is the first evidence that the kernels are *right*, not merely
well-formed.

Depends on: M2 (rung 1). Nothing here runs until a queue fetches.
