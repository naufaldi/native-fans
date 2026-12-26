#ifndef CSMC_H
#define CSMC_H

#include <stdint.h>
#include <stddef.h>
#include <mach/mach_init.h>
#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>

static inline mach_port_t csmc_mach_task_self(void) {
    return mach_task_self_;
}

// MARK: - AppleSMC Struct Definitions
// Matches AppleSMC kernel user-client ABI (kSMCHandleYPCEvent = 2).

#define KERNEL_INDEX_SMC 2

#define SMC_CMD_READ_BYTES   5
#define SMC_CMD_READ_INDEX   8
#define SMC_CMD_READ_KEYINFO 9
#define SMC_CMD_READ_PLIMIT  11
#define SMC_CMD_READ_VERS    12

// Note: write command constant is intentionally NOT exposed in CSMC.h
// to preserve structural write isolation. Only the privileged writer target defines it.

typedef struct {
    char     major;
    char     minor;
    char     build;
    char     reserved[1];
    uint16_t release;
} SMCKeyData_vers_t;

typedef struct {
    uint16_t version;
    uint16_t length;
    uint32_t cpuPLimit;
    uint32_t gpuPLimit;
    uint32_t memPLimit;
} SMCKeyData_pLimitData_t;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    char     dataAttributes;
} SMCKeyData_keyInfo_t;

typedef uint8_t SMCBytes_t[32];

typedef struct {
    uint32_t                key;
    SMCKeyData_vers_t       vers;
    SMCKeyData_pLimitData_t pLimitData;
    SMCKeyData_keyInfo_t    keyInfo;
    uint8_t                 result;
    uint8_t                 status;
    uint8_t                 data8;
    uint32_t                data32;
    SMCBytes_t              bytes;
} SMCKeyData_t;

// MARK: - Read-Only IOHID Temperature Sensor Helper

typedef struct {
    char name[128];
    double celsius;
} CSMC_HIDTempSample;

/// Reads Apple Vendor IOHID temperature sensors (page 0xff00, usage 5).
/// Returns number of samples written to `outSamples` (up to `maxSamples`).
size_t csmc_read_hid_temperatures(CSMC_HIDTempSample * _Nonnull outSamples, size_t maxSamples);

#endif /* CSMC_H */
