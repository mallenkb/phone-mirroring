# Release secrets

The Verify release workflow (`.github/workflows/release.yml`) uses six GitHub
Actions secrets to check packaging and signing. It has read-only repository
access. Follow [the release workflow](../RELEASE_WORKFLOW.md) to publish the
Xcode export and update the website.

Secret status below was recorded on 2026-07-04.

| Secret | Status | What it is |
| --- | --- | --- |
| `APPLE_CERTIFICATE_P12_BASE64` | ❌ missing | Base64 of the exported Developer ID Application certificate **and its private key** (`.p12`) |
| `APPLE_CERTIFICATE_PASSWORD` | ❌ missing | Password chosen when exporting that `.p12` |
| `APP_SPECIFIC_PASSWORD` | ❌ missing | App-specific password for the Apple ID (notarization) |
| `APPLE_ID` | ✅ set | Apple ID email used for notarization |
| `APPLE_TEAM_ID` | ✅ set | Team ID (982T43ATCM, Nokofio Platforms Ltd) |
| `SPARKLE_PRIVATE_ED_KEY` | ✅ set | Sparkle EdDSA private key for appcast signing |

## Producing the missing three (owner-only, ~10 minutes)

1. **Developer ID certificate (.p12).** You need a **Developer ID
   Application** certificate — note this is a *different type* from the
   "Apple Development"/"Apple Distribution" certs. Create/download it at
   <https://developer.apple.com/account/resources/certificates> (type:
   Developer ID Application), double-click to install, then in Keychain
   Access: right-click the certificate → Export → .p12 with a password.

   Installing a `.cer` file alone is not sufficient: it must pair with the
   private key created with the same Certificate Signing Request. Before
   exporting, verify that this command prints a `Developer ID Application`
   identity for team `982T43ATCM`:

   ```sh
   security find-identity -v -p codesigning | grep 'Developer ID Application'
   ```

   If it prints nothing, recreate the Certificate Signing Request in Keychain
   Access on the Mac that will export the `.p12`, then issue and install a new
   Developer ID Application certificate from that request. The `.cer` cannot
   be used for signing or exported as a usable `.p12` without that private key.

   ```sh
   base64 -i DeveloperID.p12 | gh secret set APPLE_CERTIFICATE_P12_BASE64
   gh secret set APPLE_CERTIFICATE_PASSWORD   # paste the export password
   ```

2. **App-specific password.** Create at <https://account.apple.com> →
   Sign-In and Security → App-Specific Passwords.

   ```sh
   gh secret set APP_SPECIFIC_PASSWORD        # paste the xxxx-xxxx-xxxx-xxxx value
   ```

3. Rerun the verification job for the existing tag. Confirm that the signed
   app's `TeamIdentifier` matches `APPLE_TEAM_ID` and the artifact checks pass.

## Why this matters beyond distribution

A stable Developer ID signature is also the permanent fix for the recurring
macOS **Local Network / TCC identity churn** (INVARIANTS.md rules 8–9): the
permission grant is keyed to the signing identity, so ad-hoc or
per-machine-cert builds keep resetting it.
