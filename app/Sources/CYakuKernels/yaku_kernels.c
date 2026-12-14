#include "yaku_kernels.h"

#if defined(__APPLE__) && defined(__aarch64__)
uint32_t yaku_adler32_arm64(uint32_t state, const uint8_t *bytes, size_t count);
#endif

uint32_t yaku_adler32(uint32_t state, const uint8_t *bytes, size_t count) {
    if (count == 0) return state;
#if defined(__APPLE__) && defined(__aarch64__)
    return yaku_adler32_arm64(state, bytes, count);
#else
    uint64_t a = state & 0xffffu, b = state >> 16;
    // Keep reductions infrequent and accumulators bounded.
    while (count != 0) {
        size_t span = count < 5552 ? count : 5552;
        count -= span;
        while (span-- != 0) { a += *bytes++; b += a; }
        a %= 65521u;
        b %= 65521u;
    }
    return (uint32_t)((b << 16) | a);
#endif
}
