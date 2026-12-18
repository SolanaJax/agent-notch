# Signing and distribution

## Why the build is signed with a local identity

`setup-signing.sh` creates a self-signed code-signing certificate in its own keychain and adds that keychain to the search list. Without it, `build-app.sh` falls back to ad-hoc signing and says so.

The reason is how macOS binds permissions. An ad-hoc signature gives the app a designated requirement of `cdhash H"..."`, a hash of the exact binary, so every rebuild silently invalidates the Accessibility grant and the keychain access list. System Settings keeps showing the toggle on while the app is refused. A stable certificate makes the requirement

```
identifier "local.agentnotch.app" and certificate leaf = H"..."
```

which survives rebuilds. Grant once, keep it. `./scripts/setup-signing.sh --uninstall` removes the identity and keychain. Creating or removing the local identity clears the app's Accessibility and Automation records, because a grant made under the previous certificate would otherwise show as enabled while the rebuilt app is refused. If you switch signing modes by hand, run `tccutil reset Accessibility local.agentnotch.app` once, while `dist/AgentNotch.app` exists, to clear the stale record.

`build-app.sh` prefers an Apple-issued identity when one exists (*Apple Development* or *Developer ID Application*), then the local identity, then ad-hoc. On a Mac with several teams, set `AGENTNOTCH_SIGN_IDENTITY` to the exact identity name to pin it; a changing identity changes the designated requirement and invalidates the Accessibility grant.

## Why keychain dialogs are rare

This section only applies to Claude with **Ask Anthropic for Claude usage** on in **Settings → Extras**. Off, which is the default, the app reads no Claude token and keeps no copy of one.

The stable identity settles Accessibility but not the keychain, which has a second gate. Since macOS Sierra every item carries a partition list naming the apps allowed in, identified by Team ID, or by cdhash when the certificate has no Team ID. A rebuild is a new cdhash and a stranger to that list. Claude Code itself sometimes resets the whole list when it refreshes a token, throwing out every grant the user ever gave.

So per-app grants to that item are not durable, and the app does not lean on them. Reads go silently, in this order: a `.credentials.json` file if the login has one, the app's own cached copy, Claude Code's item directly, and then through `/usr/bin/security`, the same tool Claude Code writes the item with, which the item's own access list always readmits. That last path needs no per-app grant, survives rebuilds and list resets alike, and stays strictly read-only. A dialog can only appear if every silent path fails.

The app keeps its own copy of each Claude token it read from the keychain in a keychain item it owns, `AgentNotch-credentials-<hash>`, because an app reads its own items without a dialog. Those copies are the only keychain items it ever writes or deletes. Turning the switch off deletes them all, found by their label and name, so also one of a login hidden or removed since.

## Distributing a build

Share the repository, not the built `.app`. A copied bundle signed with a local identity is blocked by Gatekeeper on another Mac, and its permission grants do not transfer.

A downloadable release needs a *Developer ID Application* certificate and notarisation, which need a paid Apple Developer account. With one:

1. `build-app.sh` picks the Developer ID identity automatically and, for that identity only, signs with the hardened runtime, a secure timestamp, and `App/Entitlements.plist` (the Apple Events entitlement that terminal tab selection needs under the hardened runtime).
2. Notarisation takes an archive, not a bare bundle: `ditto -c -k --keepParent dist/AgentNotch.app dist/AgentNotch.zip`, then `xcrun notarytool submit dist/AgentNotch.zip --keychain-profile <name> --wait`, then `xcrun stapler staple dist/AgentNotch.app`.
3. Ship the stapled bundle in a fresh zip or disk image.

A Homebrew cask is only possible with a notarised download.

An *Apple Development* certificate from a free Apple ID (Xcode → Settings → Accounts → Manage Certificates) has a Team ID, which makes keychain grants durable across rebuilds on your own Mac, but does not allow distribution.
