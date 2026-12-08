/*
 * uClibc-ng 1.0.39 compatibility shims for Zig stdlib (RetroFW 2.3+ / RS-97 Plus).
 *
 * Zig's stdlib expects glibc/musl `getauxval()` when compiled for `mipsel-linux-gnueabihf`.
 * uClibc-ng 1.0.39 does not export `getauxval`; providing this weak shim lets Zig's
 * full `std` (allocators, stack traces, etc.) link cleanly against RetroFW's libc.so.0.
 */
#include <errno.h>

#define AT_PAGESZ 6UL

__attribute__((weak))
unsigned long getauxval(unsigned long type)
{
    if (type == AT_PAGESZ)
        return 4096UL; /* JZ4760B Linux 2.6.31.3 fixed 4 KB page size */
    errno = ENOENT;
    return 0UL;
}
