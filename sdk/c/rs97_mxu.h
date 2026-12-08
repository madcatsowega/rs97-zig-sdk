/*
 * RS-97 Plus / Ingenic JZ4760B Base MXU 1.0 SIMD Intrinsics (C / C++)
 *
 * Every opcode below is empirically silicon-verified on JZ4760B (RS-97 Plus,
 * both 660 MHz Main CPU and 330 MHz AUX Core) using raw .word encodings so
 * stock LLVM/Clang (`zig cc` / `zig c++`) works without needing `mxu_as`.
 *
 * STRICT JZ4760B HARDWARE RULE:
 *   Base MXU 1.0 does NOT support MXU-enhance ops (S32AND, S32OR, S32XOR).
 *   Always call rs97_mxu_enable() once per thread before running MXU ops
 *   (RetroFW Kernel+ #12+ preserves xr1..xr16 across context switches).
 */
#ifndef RS97_MXU_H
#define RS97_MXU_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Enable Base MXU 1.0 on the calling thread (S32I2M xr16, 1).
 * No-op on non-MIPS host builds so unit tests run identically on Windows/Linux. */
static inline void rs97_mxu_enable(void)
{
#if defined(__mips__)
    __asm__ __volatile__(
        "li    $8, 1\n\t"
        ".word 0x7008042f\n\t" /* S32I2M xr16, $8 */
        ::: "$8", "memory"
    );
#endif
}

/* Silicon-verified Q8MUL RGB/RGBA channel multiply:
 * Computes [0, (aR*bR)>>8, (aG*bG)>>8, (aB*bB)>>8] | alpha_mask in 1 SIMD op. */
static inline uint32_t rs97_mxu_mul_rgb8(uint32_t a_rgb, uint32_t b_rgb, uint32_t alpha_mask)
{
#if defined(__mips__)
    uint32_t hi_w, lo_w;
    __asm__ __volatile__(
        "move  $8, %2\n\t"
        "move  $9, %3\n\t"
        ".word 0x700800af\n\t" /* S32I2M xr2, $8  */
        ".word 0x700900ef\n\t" /* S32I2M xr3, $9  */
        ".word 0x7014c938\n\t" /* Q8MUL  xr4, xr2, xr3, xr5 */
        ".word 0x7009012e\n\t" /* S32M2I xr4, $9  */
        ".word 0x700a016e\n\t" /* S32M2I xr5, $10 */
        "move  %0, $9\n\t"
        "move  %1, $10\n\t"
        : "=r"(hi_w), "=r"(lo_w)
        : "r"(a_rgb), "r"(b_rgb)
        : "$8", "$9", "$10"
    );
    uint32_t r = (hi_w >> 8)  & 0xFFU;
    uint32_t g = (lo_w >> 24) & 0xFFU;
    uint32_t b = (lo_w >> 8)  & 0xFFU;
    return alpha_mask | (r << 16) | (g << 8) | b;
#else
    uint32_t r = (((a_rgb >> 16) & 0xFFU) * ((b_rgb >> 16) & 0xFFU)) >> 8;
    uint32_t g = (((a_rgb >> 8)  & 0xFFU) * ((b_rgb >> 8)  & 0xFFU)) >> 8;
    uint32_t b = ((a_rgb & 0xFFU) * (b_rgb & 0xFFU)) >> 8;
    return alpha_mask | (r << 16) | (g << 8) | b;
#endif
}

/* Silicon-verified signed int16 dot product using S32LDI + D16MAC_AA_WW.
 * Achieves ~205 MMAC/s @ 420 MHz / ~323 MMAC/s @ 660 MHz on JZ4760B.
 * Requires a and b to be 4-byte aligned; handles arbitrary length n. */
static inline int32_t rs97_mxu_dot_i16(const int16_t *a, const int16_t *b, size_t n)
{
    int32_t acc = 0;
#if defined(__mips__)
    size_t pairs = n >> 1;
    if (pairs > 0 && (((uintptr_t)a | (uintptr_t)b) & 3U) == 0) {
        const uint8_t *pa = (const uint8_t *)a - 4;
        const uint8_t *pb = (const uint8_t *)b - 4;
        uint32_t sum_hi = 0, sum_lo = 0;
        size_t cnt = pairs;
        __asm__ __volatile__(
            "move  $4, %2\n\t"
            "move  $5, %3\n\t"
            ".word 0x7000006f\n\t" /* S32I2M xr1, $0 */
            ".word 0x700000af\n\t" /* S32I2M xr2, $0 */
            "1:\n\t"
            ".word 0x708004d4\n\t" /* S32LDI xr3, $4, 4 */
            ".word 0x70a00514\n\t" /* S32LDI xr4, $5, 4 */
            ".word 0x70090c4a\n\t" /* D16MAC xr1, xr3, xr4, xr2, AA, WW */
            "addiu %4, %4, -1\n\t"
            "bnez  %4, 1b\n\t"
            "nop\n\t"
            ".word 0x7009006e\n\t" /* S32M2I xr1, $9  */
            ".word 0x700a00ae\n\t" /* S32M2I xr2, $10 */
            "move  %0, $9\n\t"
            "move  %1, $10\n\t"
            : "=r"(sum_hi), "=r"(sum_lo), "+r"(pa), "+r"(pb), "+r"(cnt)
            :
            : "$4", "$5", "$9", "$10", "memory"
        );
        acc = (int32_t)sum_hi + (int32_t)sum_lo;
        if (n & 1U) {
            acc += (int32_t)a[n - 1] * (int32_t)b[n - 1];
        }
        return acc;
    }
#endif
    for (size_t i = 0; i < n; i++) {
        acc += (int32_t)a[i] * (int32_t)b[i];
    }
    return acc;
}

#ifdef __cplusplus
}
#endif

#endif /* RS97_MXU_H */
