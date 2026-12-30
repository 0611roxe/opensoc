#include "socgen_driver.h"

int socgen_bus_probe_test(const struct socgen_device *device, uint32_t *value)
{
  if (device == 0 || value == 0 || device->size < 4u) return 0;
  *value = socgen_read32(device->base);
  return 1;
}
