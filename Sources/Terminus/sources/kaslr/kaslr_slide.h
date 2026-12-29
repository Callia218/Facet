#ifndef TERMINUS_KASLR_SLIDE_H
#define TERMINUS_KASLR_SLIDE_H

#include <stdint.h>
#include "kernel_layout.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*KSLideLogCallback)(void *context, const char *message);

typedef enum {
    KSLideStatusPass = 0,
    KSLideStatusNotFound = 1,
    KSLideStatusKernelcacheUnavailable = 2,
    KSLideStatusTriggerUnavailable = 3,
    KSLideStatusError = -1,
} KSLideStatus;

typedef struct {
    uint64_t slide;
    uint64_t staticKernelBase;
    uint64_t runtimeKernelBase;
    KRWKernelLayout kernelLayout;
} KSLideResult;

// Recover the current boot's slide using the freed-page disclosure. The
// kernelcache must be the exact release image for the running machine/build;
// it is checked against kern.uuid or kern.version before any grooming starts.
KSLideStatus kslide_resolve(const char *kernelcachePath,
                            const char *writableDirectory,
                            unsigned timeoutSeconds,
                            KSLideLogCallback callback,
                            void *callbackContext,
                            KSLideResult *result);

// Facet-local hook for a signed lara-f2 alias profile whose kernel_uuid is the
// explicit wildcard. It skips only the running-kernel UUID/version comparison
// in kc_is_running; the kernelcache must still parse, derive a layout, and win
// the KASLR return-address vote. The flag is consumed by kslide_resolve.
void kslide_set_alias_kernelcache_allowed(int allowed);

// Facet-local: require the decompressed kernelcache to have this hex SHA-256
// (64 hex characters) before deriving a layout. The value is consumed by the
// next kslide_resolve call. Pass NULL to clear it.
void kslide_set_expected_kernelcache_sha256(const char *hex);

const char *kslide_last_reason(void);

#ifdef __cplusplus
}
#endif

#endif
