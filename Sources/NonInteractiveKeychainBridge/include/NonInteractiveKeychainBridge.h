#ifndef NON_INTERACTIVE_KEYCHAIN_BRIDGE_H
#define NON_INTERACTIVE_KEYCHAIN_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

int32_t FLGetKeychainInteractionAllowed(bool *allowed);
int32_t FLSetKeychainInteractionAllowed(bool allowed);

int32_t FLReadGenericPasswordWithoutInteraction(
    const uint8_t *service,
    size_t service_length,
    const uint8_t *account,
    size_t account_length,
    uint8_t **value,
    size_t *value_length,
    bool *found
);

void FLFreeKeychainBytes(uint8_t *value);

int32_t FLRunIsolatedNonInteractiveReadTest(
    const char *keychain_path,
    const char *keychain_password,
    bool *value_read,
    bool *locked_read_blocked
);

#endif
