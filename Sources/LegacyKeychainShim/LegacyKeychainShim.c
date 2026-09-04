#include "LegacyKeychainShim.h"
#include <Security/Security.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

bool agentnotch_keychain_set_interaction_allowed(bool allowed) {
    Boolean previous = true;
    SecKeychainGetUserInteractionAllowed(&previous);
    SecKeychainSetUserInteractionAllowed(allowed ? true : false);
    return previous;
}

CFStringRef agentnotch_kSecUseAuthenticationUI(void) { return kSecUseAuthenticationUI; }
CFStringRef agentnotch_kSecUseAuthenticationUIFail(void) { return kSecUseAuthenticationUIFail; }

#pragma clang diagnostic pop
