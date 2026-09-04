#ifndef LEGACY_KEYCHAIN_SHIM_H
#define LEGACY_KEYCHAIN_SHIM_H

#include <CoreFoundation/CoreFoundation.h>
#include <stdbool.h>

/// Wrappers over Security.framework calls that Apple has deprecated but that are
/// still the only way to read a login-keychain item without an access dialog. The
/// replacement, LAContext.interactionNotAllowed, governs the data-protection
/// keychain, which is not where the CLIs keep their tokens. Isolated here so the
/// deprecation is acknowledged once, in C, instead of warned about on every build.

/// Returns the previous value.
bool agentnotch_keychain_set_interaction_allowed(bool allowed);

/// The `kSecUseAuthenticationUI` key and its `Fail` value, as a pair.
CFStringRef _Nonnull agentnotch_kSecUseAuthenticationUI(void) CF_RETURNS_NOT_RETAINED;
CFStringRef _Nonnull agentnotch_kSecUseAuthenticationUIFail(void) CF_RETURNS_NOT_RETAINED;

#endif
