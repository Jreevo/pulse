#include "PulseSensorsC.h"
#include <IOKit/IOKitLib.h>
#include <string.h>

// Layout expected by the AppleSMC driver (80 bytes); not in any public header.
typedef struct { uint8_t major, minor, build, reserved; uint16_t release; } SMCVersion;
typedef struct { uint16_t version, length; uint32_t cpu, gpu, mem; } SMCLimits;
typedef struct { uint32_t size, type; uint8_t attributes; } SMCKeyInfo;
typedef struct {
    uint32_t key;
    SMCVersion version;
    SMCLimits limits;
    SMCKeyInfo info;
    uint8_t result, status, command;
    uint32_t index;
    uint8_t bytes[32];
} SMCParam;
_Static_assert(sizeof(SMCParam) == 80, "AppleSMC expects an 80-byte struct");

enum { kSMCSelector = 2, kSMCReadBytes = 5, kSMCWriteBytes = 6, kSMCReadKeyInfo = 9 };

static io_connect_t sConnection = 0;

static int smc_open(void) {
    if (sConnection) return 0;
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!service) return -1;
    kern_return_t r = IOServiceOpen(service, mach_task_self(), 0, &sConnection);
    IOObjectRelease(service);
    if (r != KERN_SUCCESS) sConnection = 0;
    return r;
}

static int smc_call(SMCParam *in, SMCParam *out) {
    size_t size = sizeof(SMCParam);
    memset(out, 0, sizeof *out);
    kern_return_t r = IOConnectCallStructMethod(sConnection, kSMCSelector, in, sizeof *in, out, &size);
    if (r == KERN_SUCCESS && size != sizeof *out) r = kIOReturnUnderrun;
    if (r != KERN_SUCCESS) {
        // The connection itself failed (not the SMC saying no), so open a fresh one next time.
        IOServiceClose(sConnection);
        sConnection = 0;
        return r;
    }
    return out->result;
}

static int smc_info(const char *key, SMCParam *in, SMCKeyInfo *info) {
    if (strlen(key) != 4) return -1;
    int r = smc_open();
    if (r) return r;
    memset(in, 0, sizeof *in);
    const uint8_t *k = (const uint8_t *)key;
    in->key = (uint32_t)k[0] << 24 | (uint32_t)k[1] << 16 | (uint32_t)k[2] << 8 | k[3];
    in->command = kSMCReadKeyInfo;
    SMCParam out;
    r = smc_call(in, &out);
    if (r) return r;
    if (out.info.size == 0 || out.info.size > sizeof out.bytes) return -1;
    *info = out.info;
    in->info.size = info->size;
    return 0;
}

int pulse_smc_read(const char *key, uint8_t bytes[32], uint32_t *size, uint32_t *type) {
    SMCParam in, out;
    SMCKeyInfo info;
    int r = smc_info(key, &in, &info);
    if (r) return r;
    in.command = kSMCReadBytes;
    r = smc_call(&in, &out);
    if (r) return r;
    memcpy(bytes, out.bytes, sizeof out.bytes);
    *size = info.size;
    *type = info.type;
    return 0;
}

int pulse_smc_write(const char *key, const uint8_t *bytes, uint32_t size) {
    SMCParam in, out;
    SMCKeyInfo info;
    int r = smc_info(key, &in, &info);
    if (r) return r;
    if (info.size != size) return -1;
    in.command = kSMCWriteBytes;
    memcpy(in.bytes, bytes, size);
    return smc_call(&in, &out);
}
