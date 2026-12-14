#ifndef YAKU_KERNELS_H
#define YAKU_KERNELS_H
#include <stddef.h>
#include <stdint.h>
uint32_t yaku_adler32(uint32_t state, const uint8_t *bytes, size_t count);
#endif
