#include "socgen_driver.h"

int socgen_register_rw_test(const struct socgen_device *device,
                            uint32_t *actual, uint32_t *expected)
{
  if (device == 0 || actual == 0 || expected == 0 || device->size < 4u) return 0;
  *expected = UINT32_C(0x5aa55aa5);
  socgen_write32(device->base, *expected);
  *actual = socgen_read32(device->base);
  return *actual == *expected;
}
