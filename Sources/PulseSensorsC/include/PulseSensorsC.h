#pragma once

/// Average Apple Silicon die temperature in °C, or a negative value if unavailable.
double pulse_cpu_temperature(void);
/// Hottest of the sampled die sensors in °C, or a negative value if fewer than half could be read.
/// For safety decisions, where an average could hide a hot spot.
double pulse_cpu_temperature_hottest(void);

/// System Management Controller (SMC) access, used for the fans. Reading works for any user;
/// writing needs root. All functions return 0 on success. Not thread-safe: use from one thread or queue.
#define PULSE_SMC_NOT_FOUND 0x84   // this Mac has no such key
#include <stdint.h>

/// Reads a key's raw bytes. `size` receives the length and `type` the four-character type code.
int pulse_smc_read(const char *key, uint8_t bytes[32], uint32_t *size, uint32_t *type);
/// Writes a key. `size` must match the key's own size.
int pulse_smc_write(const char *key, const uint8_t *bytes, uint32_t size);
