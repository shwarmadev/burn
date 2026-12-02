#include "NonInteractiveKeychainBridge.h"

#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
int32_t FLGetKeychainInteractionAllowed(bool *allowed) {
    if (allowed == NULL) {
        return errSecParam;
    }
    Boolean current = true;
    OSStatus status = SecKeychainGetUserInteractionAllowed(&current);
    *allowed = current;
    return status;
}

int32_t FLSetKeychainInteractionAllowed(bool allowed) {
    return SecKeychainSetUserInteractionAllowed(allowed);
}

static OSStatus read_generic_password(
    CFTypeRef keychain_or_array,
    const uint8_t *service,
    size_t service_length,
    const uint8_t *account,
    size_t account_length,
    uint8_t **value,
    size_t *value_length,
    bool *found
) {
    *value = NULL;
    *value_length = 0;
    *found = false;

    UInt32 copied_length = 0;
    void *copied_value = NULL;
    OSStatus status = SecKeychainFindGenericPassword(
        keychain_or_array,
        (UInt32)service_length,
        (const char *)service,
        (UInt32)account_length,
        (const char *)account,
        &copied_length,
        &copied_value,
        NULL
    );
    if (status == errSecItemNotFound) {
        return errSecSuccess;
    }
    if (status != errSecSuccess) {
        return status;
    }

    if (copied_length > 0) {
        *value = malloc(copied_length);
        if (*value == NULL) {
            SecKeychainItemFreeContent(NULL, copied_value);
            return errSecAllocate;
        }
        memcpy(*value, copied_value, copied_length);
    }
    *value_length = copied_length;
    *found = true;
    SecKeychainItemFreeContent(NULL, copied_value);
    return errSecSuccess;
}

static OSStatus with_interaction_disabled(
    CFTypeRef keychain_or_array,
    const uint8_t *service,
    size_t service_length,
    const uint8_t *account,
    size_t account_length,
    uint8_t **value,
    size_t *value_length,
    bool *found
) {
    SecKeychainRef keychain = NULL;
    OSStatus status;
    if (keychain_or_array == NULL) {
        status = SecKeychainCopyDefault(&keychain);
    } else if (CFGetTypeID(keychain_or_array) == SecKeychainGetTypeID()) {
        keychain = (SecKeychainRef)CFRetain(keychain_or_array);
        status = errSecSuccess;
    } else {
        status = errSecParam;
    }
    if (status != errSecSuccess) {
        return status;
    }
    SecKeychainStatus keychain_status = 0;
    status = SecKeychainGetStatus(keychain, &keychain_status);
    CFRelease(keychain);
    if (status != errSecSuccess) {
        return status;
    }
    if ((keychain_status & kSecUnlockStateStatus) == 0) {
        return errSecInteractionNotAllowed;
    }

    Boolean previous_interaction = true;
    status = SecKeychainGetUserInteractionAllowed(&previous_interaction);
    if (status != errSecSuccess) {
        return status;
    }
    status = SecKeychainSetUserInteractionAllowed(false);
    if (status != errSecSuccess) {
        return status;
    }

    status = read_generic_password(
        keychain_or_array,
        service,
        service_length,
        account,
        account_length,
        value,
        value_length,
        found
    );
    OSStatus restore_status = SecKeychainSetUserInteractionAllowed(previous_interaction);
    return status == errSecSuccess ? restore_status : status;
}

int32_t FLReadGenericPasswordWithoutInteraction(
    const uint8_t *service,
    size_t service_length,
    const uint8_t *account,
    size_t account_length,
    uint8_t **value,
    size_t *value_length,
    bool *found
) {
    if (service == NULL || account == NULL || value == NULL
        || value_length == NULL || found == NULL
        || service_length > UINT32_MAX || account_length > UINT32_MAX) {
        return errSecParam;
    }
    return with_interaction_disabled(
        NULL,
        service,
        service_length,
        account,
        account_length,
        value,
        value_length,
        found
    );
}

void FLFreeKeychainBytes(uint8_t *value) {
    free(value);
}

int32_t FLRunIsolatedNonInteractiveReadTest(
    const char *keychain_path,
    const char *keychain_password,
    bool *value_read,
    bool *locked_read_blocked
) {
    if (keychain_path == NULL || keychain_password == NULL
        || value_read == NULL || locked_read_blocked == NULL) {
        return errSecParam;
    }
    *value_read = false;
    *locked_read_blocked = false;

    const uint8_t service[] = "burn-isolated-read";
    const uint8_t account[] = "isolated-test";
    const uint8_t expected[] = "dummy-value";
    SecKeychainRef keychain = NULL;
    SecKeychainItemRef item = NULL;
    uint8_t *value = NULL;
    size_t value_length = 0;
    bool found = false;

    OSStatus status = SecKeychainCreate(
        keychain_path,
        (UInt32)strlen(keychain_password),
        keychain_password,
        false,
        NULL,
        &keychain
    );
    if (status == errSecSuccess) {
        status = SecKeychainAddGenericPassword(
            keychain,
            (UInt32)(sizeof(service) - 1),
            (const char *)service,
            (UInt32)(sizeof(account) - 1),
            (const char *)account,
            (UInt32)(sizeof(expected) - 1),
            expected,
            &item
        );
    }
    if (status == errSecSuccess) {
        status = with_interaction_disabled(
            keychain,
            service,
            sizeof(service) - 1,
            account,
            sizeof(account) - 1,
            &value,
            &value_length,
            &found
        );
    }
    if (status == errSecSuccess) {
        *value_read = found
            && value_length == sizeof(expected) - 1
            && memcmp(value, expected, sizeof(expected) - 1) == 0;
        FLFreeKeychainBytes(value);
        value = NULL;
        status = SecKeychainLock(keychain);
    }
    if (status == errSecSuccess) {
        OSStatus blocked_status = with_interaction_disabled(
            keychain,
            service,
            sizeof(service) - 1,
            account,
            sizeof(account) - 1,
            &value,
            &value_length,
            &found
        );
        *locked_read_blocked = blocked_status != errSecSuccess;
        status = SecKeychainUnlock(
            keychain,
            (UInt32)strlen(keychain_password),
            keychain_password,
            true
        );
    }

    FLFreeKeychainBytes(value);
    if (item != NULL) {
        CFRelease(item);
    }
    if (keychain != NULL) {
        OSStatus delete_status = SecKeychainDelete(keychain);
        if (status == errSecSuccess) {
            status = delete_status;
        }
        CFRelease(keychain);
    }
    return status;
}
#pragma clang diagnostic pop
