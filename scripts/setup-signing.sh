#!/bin/zsh
set -euo pipefail

# Creates a local, self-signed code-signing identity for AgentNotch.
#
# Why: ad-hoc signing (`codesign --sign -`) gives the app a designated requirement
# of `cdhash H"..."`, a hash of the exact binary. macOS ties the Accessibility
# grant to that requirement, so every rebuild invalidates it while System Settings
# keeps showing a stale, enabled-looking row. Signing with a stable certificate
# makes the requirement `identifier "local.agentnotch.app" and certificate leaf =
# H"..."`, which survives rebuilds: grant Accessibility once and it keeps working.
#
# The identity lives in its own keychain, never the login keychain. That keychain
# is added to the user search list because `codesign --keychain` alone will not
# find an identity outside it. Undo everything with:
#
#   ./scripts/setup-signing.sh --uninstall
#
# This certificate is self-signed and deliberately untrusted. It establishes a
# stable identity for local TCC purposes only. Use Developer ID signing and
# notarization before distributing the app to anyone else.

identity="AgentNotch Local Signing"
keychain="agentnotch-signing.keychain"
keychain_path="$HOME/Library/Keychains/${keychain}-db"
config_dir="$HOME/.config/agentnotch"
pass_file="$config_dir/signing.pass"

# Current user search list, one absolute path per line, quotes stripped.
search_list() {
  security list-keychains -d user | sed 's/^[[:space:]]*"//; s/"$//'
}

# Permission records are bound to the signing certificate. A grant made for one
# identity leaves System Settings showing the toggle on while an app signed with
# the next identity is refused, so any identity change clears the records. This
# needs the built bundle to still exist; when it does not, there is nothing to clear.
reset_permissions() {
  for service in Accessibility AppleEvents; do
    tccutil reset "$service" local.agentnotch.app >/dev/null 2>&1 || true
  done
}

if [[ ${1:-} == "--uninstall" ]]; then
  reset_permissions
  remaining=(${(f)"$(search_list)"})
  remaining=(${remaining:#*agentnotch-signing*})
  (( ${#remaining} )) && security list-keychains -d user -s "${remaining[@]}"
  security delete-keychain "$keychain" 2>/dev/null && echo "Removed $keychain."
  rm -f "$pass_file"
  echo "Search list restored. Builds fall back to ad-hoc signing."
  exit 0
fi

if [[ -f $pass_file ]] && security find-certificate -c "$identity" "$keychain" >/dev/null 2>&1; then
  echo "Signing identity \"$identity\" is already installed."
else
  mkdir -p "$config_dir"
  chmod 700 "$config_dir"

  # No pipeline here on purpose: `head -c` closing the pipe early makes the writer
  # fail, which `pipefail` would turn into a silent exit under `set -e`.
  password=$(/usr/bin/openssl rand -hex 24)
  printf '%s' "$password" >"$pass_file"
  chmod 600 "$pass_file"

  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT

  # The system OpenSSL (LibreSSL) writes a PKCS#12 that `security import` accepts.
  # A Homebrew OpenSSL 3 first in PATH defaults to AES/PBKDF2, which it rejects.
  /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$work/key.pem" -out "$work/cert.pem" \
    -subj "/CN=$identity" \
    -addext "extendedKeyUsage=critical,codeSigning" \
    -addext "basicConstraints=critical,CA:false" \
    -addext "keyUsage=critical,digitalSignature" >/dev/null 2>&1

  /usr/bin/openssl pkcs12 -export -out "$work/id.p12" \
    -inkey "$work/key.pem" -in "$work/cert.pem" \
    -passout "pass:$password" -name "$identity" >/dev/null 2>&1

  security delete-keychain "$keychain" 2>/dev/null || true
  security create-keychain -p "$password" "$keychain"
  security set-keychain-settings "$keychain"
  security unlock-keychain -p "$password" "$keychain"
  security import "$work/id.p12" -k "$keychain" -P "$password" -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain" >/dev/null 2>&1

  reset_permissions
  echo "Created signing identity \"$identity\" in $keychain."
fi

current=(${(f)"$(search_list)"})
if (( ! ${current[(I)*agentnotch-signing*]} )); then
  security list-keychains -d user -s "${current[@]}" "$keychain_path"
  echo "Added $keychain to the user keychain search list."
fi

echo "Next: ./scripts/build-app.sh, then grant Accessibility once when prompted."
