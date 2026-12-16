# Signing and Accessibility permission

> Keep this file in sync with the code: update it in the same change whenever you alter `build.sh` signing, permission handling, or the related log messages. See "Keep the docs current" in [AGENTS.md](../AGENTS.md).

Vim mode and click hints need **Accessibility** permission (TCC service `kTCCServiceAccessibility`): for their keyboard event taps, for reading other apps' UI (text fields; clickable elements), and for posting clicks. App switching (Carbon hotkeys) works without it. Without it, the click hints hotkey shows "Spearo needs Accessibility access" and the system prompt.

macOS ties the approval to the app's **designated requirement** (DR), recorded when the user flips the switch. If a later build's signature doesn't satisfy that stored requirement, the switch in System Settings still looks on, but the app is denied. Spearo then logs `Event tap not installed (accessibility trusted: false)` and vim mode silently does nothing (click hints log `Click hints need Accessibility permission`, or `couldn't create the event tap`).

## Why rebuilds lose the approval

`build.sh` signs ad-hoc by default (`codesign --sign -`), which is what CI needs. An ad-hoc DR is just the binary's cdhash, which changes every build, so every rebuild needs a fresh approval.

## Stable signing (`SPEARO_SIGN_IDENTITY`)

```sh
security find-identity -v -p codesigning          # list identities
export SPEARO_SIGN_IDENTITY="Developer ID Application: Name (TEAMID)"   # name or SHA-1
./build.sh
```

With the variable set, `build.sh` resolves the identity to its certificate SHA-1 and signs with an **explicit** requirement:

```
designated => identifier "com.spearo.app" and certificate leaf = H"<cert sha1>"
```

That stays the same across builds as long as the certificate does, so one approval lasts. The variable is only read when you build — put the `export` in the shell profile, or builds silently go back to ad-hoc.

### Why the explicit requirement
Letting `codesign` generate the DR is fragile: it builds it from the certificate chain *as the local keychain's trust settings see it*. On the original dev machine the Developer ID certificate had a user trust override ("Trust As Root" for code signing), so `codesign` produced `certificate root = H"<leaf sha1>"`. macOS evaluates the real chain (leaf → Developer ID CA G2 → Apple Root CA), so that requirement never held — `codesign --verify -v Spearo.app` reported *"does not satisfy its designated Requirement"* and every approval was rejected. Pinning `certificate leaf` sidesteps chain evaluation entirely.

Check a build with:

```sh
codesign -d -r- Spearo.app      # shows the designated requirement
codesign --verify -v Spearo.app # must say "satisfies its Designated Requirement"
```

### "unable to build chain to self-signed root" / `errSecInternalComponent`
The signing certificate's intermediate CA isn't in the keychain (Xcode normally installs it). For Developer ID certificates that's "Developer ID Certification Authority (G2)" from <https://www.apple.com/certificateauthority/>. Verify it chains to an Apple root (`openssl verify -CAfile <Apple roots> <cert>`) before adding it with `security add-certificates -k ~/Library/Keychains/login.keychain-db <file>.cer`.

## Resetting a stale approval

When the stored requirement belongs to an old signature, toggling the switch doesn't help. Reset it and approve again:

```sh
tccutil reset Accessibility com.spearo.app
open Spearo.app        # shows the system prompt; the user turns Spearo on
```

Spearo polls every 2 s and installs the event tap once approved — no relaunch needed. Only the user can grant the approval; agents can reset it but not grant it.

## Diagnosing

Spearo's side:
```sh
/usr/bin/log show --last 5m --predicate 'subsystem == "com.spearo.app"' --style compact
```
`Event tap installed` means permission is working.

macOS's side (why it was denied):
```sh
/usr/bin/log show --last 10m --predicate 'process == "tccd"' --style compact | grep -A3 "subject=com.spearo.app"
```
- `AUTHREQ_RESULT … authValue=2` → allowed; `authValue=0` → denied.
- `Failed to match existing code requirement for subject com.spearo.app` → the approval belongs to a different signature: fix signing as above, then reset.
