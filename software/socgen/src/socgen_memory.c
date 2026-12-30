#include "socgen_driver.h"

int socgen_memory_rw_test(const struct socgen_device *device,
                          uint32_t *actual, uint32_t *expected)
{
  uintptr_t scratch;
  if (device == 0 || actual == 0 || expected == 0 ||
      (device->flags & (SOCGEN_DEVICE_MEMORY | SOCGEN_DEVICE_WRITABLE)) !=
      (SOCGEN_DEVICE_MEMORY | SOCGEN_DEVICE_WRITABLE) || device->size < 0x104u)
    return 0;
  scratch = device->base + UINT32_C(0x100);
  socgen_write32(scratch, UINT32_C(0xa5c3005a));
  *(volatile uint8_t *)(scratch + 1u) = UINT8_C(0x7e);
  __asm__ volatile ("fence iorw, iorw" ::: "memory");
  *actual = socgen_read32(scratch);
  *expected = UINT32_C(0xa5c37e5a);
  return *actual == *expected;
}
