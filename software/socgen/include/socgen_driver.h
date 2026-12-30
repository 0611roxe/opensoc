#ifndef SOCGEN_DRIVER_H
#define SOCGEN_DRIVER_H

#include <stdint.h>

enum socgen_provider_id {
  SOCGEN_PROVIDER_GENERIC_MEMORY = 1,
  SOCGEN_PROVIDER_GENERIC_REGISTER = 2,
  SOCGEN_PROVIDER_RISCV_CLINT = 3,
  SOCGEN_PROVIDER_RISCV_PLIC = 4,
  SOCGEN_PROVIDER_UART = 5,
  SOCGEN_PROVIDER_SOC_INFO = 9
};

enum socgen_device_flags {
  SOCGEN_DEVICE_WRITABLE = UINT32_C(1) << 0,
  SOCGEN_DEVICE_PRIMARY = UINT32_C(1) << 1,
  SOCGEN_DEVICE_MEMORY = UINT32_C(1) << 2
};

enum socgen_test_kind {
  SOCGEN_TEST_MEMORY_RW = 1,
  SOCGEN_TEST_UART_BASIC = 2,
  SOCGEN_TEST_PLIC_UART_IRQ = 3,
  SOCGEN_TEST_CLINT_SOFTWARE_IRQ = 4,
  SOCGEN_TEST_CLINT_TIMER_IRQ = 5,
  SOCGEN_TEST_BUS_PROBE = 6,
  SOCGEN_TEST_UNMAPPED_FAULT = 7,
  SOCGEN_TEST_REGISTER_RW = 8,
  SOCGEN_TEST_SOC_INFO = 12
};

struct socgen_device {
  const char *name;
  uint32_t provider;
  uintptr_t base;
  uint32_t size;
  uint32_t irq;
  uint32_t flags;
  uint32_t parameter0;
  uint32_t parameter1;
};

struct socgen_test_case {
  const char *name;
  uint32_t kind;
  uint32_t device_index;
  uint32_t auxiliary_index;
  uint32_t stage;
};

static inline void socgen_write32(uintptr_t address, uint32_t value)
{
  *(volatile uint32_t *)address = value;
  __asm__ volatile ("fence iorw, iorw" ::: "memory");
}

static inline void socgen_write16(uintptr_t address, uint16_t value)
{
  *(volatile uint16_t *)address = value;
  __asm__ volatile ("fence iorw, iorw" ::: "memory");
}

static inline void socgen_write8(uintptr_t address, uint8_t value)
{
  *(volatile uint8_t *)address = value;
  __asm__ volatile ("fence iorw, iorw" ::: "memory");
}

static inline uint8_t socgen_read8(uintptr_t address)
{
  uint8_t value = *(volatile uint8_t *)address;
  __asm__ volatile ("fence iorw, iorw" ::: "memory");
  return value;
}

static inline uint32_t socgen_read32(uintptr_t address)
{
  uint32_t value = *(volatile uint32_t *)address;
  __asm__ volatile ("fence iorw, iorw" ::: "memory");
  return value;
}

int socgen_memory_rw_test(const struct socgen_device *device,
                          uint32_t *actual, uint32_t *expected);
int socgen_bus_probe_test(const struct socgen_device *device, uint32_t *value);
int socgen_register_rw_test(const struct socgen_device *device,
                            uint32_t *actual, uint32_t *expected);
int socgen_info_test(const struct socgen_device *device,
                     uint32_t *actual, uint32_t *expected);

int socgen_uart_basic_test(const struct socgen_device *device,
                           uint32_t *actual, uint32_t *expected);
void socgen_uart_irq_enable(const struct socgen_device *device);
void socgen_uart_irq_disable(const struct socgen_device *device);

void socgen_plic_configure_source(const struct socgen_device *device,
                                  uint32_t source);
void socgen_plic_disable_source(const struct socgen_device *device,
                                uint32_t source);
uint32_t socgen_plic_claim(const struct socgen_device *device);
void socgen_plic_complete(const struct socgen_device *device, uint32_t source);

void socgen_clint_set_msip(const struct socgen_device *device, uint32_t value);
uint64_t socgen_clint_read_mtime(const struct socgen_device *device);
void socgen_clint_write_mtimecmp(const struct socgen_device *device, uint64_t value);

#endif
