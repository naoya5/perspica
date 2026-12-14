// Hand-written AArch64 NEON Assembly Adler-32 (RFC 1950)
// Processes 16 bytes per vector iteration with exact weighted accumulation.
#if defined(__APPLE__) && defined(__aarch64__)

.section __TEXT,__const
.p2align 4
L_adler_weights:
    .byte 16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1

.section __TEXT,__text,regular,pure_instructions
.globl _yaku_adler32_arm64
.p2align 4

// uint32_t yaku_adler32_arm64(uint32_t adler, const uint8_t *buf, size_t len)
// x0 = adler, x1 = buf, x2 = len
_yaku_adler32_arm64:
    // Unpack a = adler & 0xFFFF (x3), b = (adler >> 16) & 0xFFFF (x4)
    and     x3, x0, #0xffff
    ubfx    x4, x0, #16, #16

    // Early return if len == 0 or buf == NULL
    cbz     x2, .Ladler_done
    cbz     x1, .Ladler_done

    // Load constant 65521 into x5
    movz    x5, #65521

    // If len < 16, go directly to scalar tail
    cmp     x2, #16
    b.lo    .Ladler_tail

    // Load weight vector {16, 15, ..., 1} into v7
    adrp    x6, L_adler_weights@PAGE
    add     x6, x6, L_adler_weights@PAGEOFF
    ldr     q7, [x6]

.Ladler_chunk_loop:
    // Process up to 5552 bytes (347 * 16) per chunk before modulo reduction.
    // NMAX = 5552 guarantees zero 32-bit overflow in NEON accumulators.
    mov     x6, #5552
    cmp     x2, x6
    csel    x7, x6, x2, hs          // x7 = chunk_bytes = min(len, 5552)
    lsr     x8, x7, #4              // x8 = n_blocks = chunk_bytes / 16
    cbz     x8, .Ladler_tail

    // Account for initial `a` across all `n_blocks * 16` bytes:
    // b += (n_blocks * 16) * a
    lsl     x9, x8, #4              // x9 = n_blocks * 16
    sub     x2, x2, x9              // len -= n_blocks * 16
    madd    x4, x9, x3, x4          // b += (n_blocks * 16) * a

    // Zero vector accumulators:
    // v4.4s = sum of bytes (delta_a)
    // v5.4s = running sum of v4 before each block (for 16 * sum(v5))
    // v6.4s = weighted sum of bytes within each 16-byte block
    movi    v4.4s, #0
    movi    v5.4s, #0
    movi    v6.4s, #0

.p2align 4
.Ladler_vec_loop:
    ld1     {v0.16b}, [x1], #16     // Load 16 input bytes
    add     v5.4s, v5.4s, v4.4s     // v5 += previous v4
    uaddlp  v1.8h, v0.16b           // Pairwise u8 -> u16 sum
    umull   v2.8h, v0.8b, v7.8b     // Lower 8 bytes * {16..9}
    uadalp  v4.4s, v1.8h            // Accumulate byte sum into v4.4s
    umlal2  v2.8h, v0.16b, v7.16b   // Upper 8 bytes * {8..1} into v2.8h
    uadalp  v6.4s, v2.8h            // Accumulate weighted sum into v6.4s
    subs    x8, x8, #1
    b.ne    .Ladler_vec_loop

    // Horizontal reduce v4, v5, v6 (4 x u32 -> u64)
    uaddlv  d4, v4.4s               // d4 = sum(v4)
    uaddlv  d5, v5.4s               // d5 = sum(v5)
    uaddlv  d6, v6.4s               // d6 = sum(v6)

    fmov    x9, d4                  // x9 = delta_a
    fmov    x10, d5                 // x10 = sum(v5)
    fmov    x11, d6                 // x11 = sum(v6)

    add     x3, x3, x9              // a += delta_a
    add     x4, x4, x10, lsl #4     // b += 16 * sum(v5)
    add     x4, x4, x11             // b += sum(v6)

    // Reduce a %= 65521, b %= 65521
    udiv    x9, x3, x5
    msub    x3, x9, x5, x3
    udiv    x10, x4, x5
    msub    x4, x10, x5, x4

    cmp     x2, #16
    b.hs    .Ladler_chunk_loop

.Ladler_tail:
    cbz     x2, .Ladler_done

.Ladler_tail_loop:
    ldrb    w9, [x1], #1
    add     x3, x3, x9
    add     x4, x4, x3
    subs    x2, x2, #1
    b.ne    .Ladler_tail_loop

    // Final modulo 65521
    udiv    x9, x3, x5
    msub    x3, x9, x5, x3
    udiv    x10, x4, x5
    msub    x4, x10, x5, x4

.Ladler_done:
    orr     w0, w3, w4, lsl #16
    ret

#endif // __aarch64__
