#include <stdint.h>

/* Standalone firmware-builder fixture. Uses only the linker-provided stack. */
int main(void)
{
    volatile uint32_t scratch[16];
    for (unsigned i = 0; i < 16; ++i)
        scratch[i] = UINT32_C(0x76543210) ^ (i * UINT32_C(0x11111111));
    for (unsigned i = 0; i < 16; ++i)
        if (scratch[i] != (UINT32_C(0x76543210) ^ (i * UINT32_C(0x11111111))))
            return 1;
    return 0;
}
