# Bark: distribution

Release pipeline for signed, notarized builds with Sparkle auto-update.

## State (2026-07-17)

- Apple Developer Program: **LIVE**. LAB37 Media AB, Team ID `4D2U237VRC`.
- EdDSA keypair generated; public key lives in `project.yml` (`SUPublicEDKey`).
  Private key is in the login keychain of the release machine (Erik's M5 Pro).
- The whole release is scripted: `scripts/release.sh`.
- `appcast.xml` in this folder is the source of truth for the update feed. The
  script appends each release and mirrors it to the `gh-pages` branch, served at
  `https://delarc0.github.io/bark-mac/appcast.xml` (matches `SUFeedURL`).
- Release zips live on GitHub Releases; the appcast enclosure URLs point there.

## One-time machine setup

Both steps are interactive (Apple ID) and cannot be scripted:

1. **Signing**: Xcode → Settings → Accounts → sign in `erik@lab37.io` (LAB37 team).
   The export uses Xcode cloud signing (automatic, `-allowProvisioningUpdates`), so no
   Developer ID certificate needs to be in the keychain. With one there, the DMG is signed
   too; without, it ships unsigned but notarized and stapled.
2. **Notary credentials**: create an App Store Connect API key (Users and
   Access → Integrations, role Developer), then:
   ```bash
   xcrun notarytool store-credentials AC_NOTARY \
     --key /path/to/AuthKey_XXXX.p8 --key-id XXXX --issuer <issuer-uuid>
   ```

Verify readiness any time:

```bash
./scripts/release.sh --check
```

## Cutting a release

```bash
./scripts/release.sh 1.0.0 --publish
```

That does, in order: preflight (which also refuses while the app's default
models are not marked published or any file of their `model-<id>` GitHub release
does not answer: run `BarkKit/scripts/publish-models.sh`, then `--upload`, first) → release guard → `swift test` in BarkKit → bump `MARKETING_VERSION` +
`CURRENT_PROJECT_VERSION` in `project.yml` → archive Release (then restore
`BarkKit/Package.resolved`, which the archive dirties) → export with
Developer ID (`ExportOptions.plist`) → notarize (`AC_NOTARY`, waits) → staple →
verify (codesign strict, hardened-runtime flag, **audio-input entitlement**,
staple, Gatekeeper) → build + notarize a drag-to-Applications **DMG** →
`ditto` zip → Sparkle `sign_update` → append `<item>` to `appcast.xml` →
commit + push to main → GitHub Release with DMG + zip → push appcast to
`gh-pages`.

Two artifacts per release: the **DMG** is the human download (drag to
Applications sidesteps App Translocation, which breaks Sparkle updates for
apps run from ~/Downloads); the **zip** is what Sparkle pulls for updates
(the appcast enclosure points at it).

Every run except `--check` first refuses unless the branch is `main`, the tree is
clean and HEAD equals `origin/main`. Each appcast item carries
`sparkle:minimumSystemVersion` 26.0 and `sparkle:hardwareRequirements` arm64, so
installs on macOS 14/15 or on an Intel Mac are never offered a build that will not
launch (the Release build is arm64 only).

Without `--publish` it stops after local verification and pushes nothing
(dry run; reset with `git checkout -- project.yml distribution/appcast.xml`).

If a publish step fails after the "Release X" commit, do not rerun the script: it
stops at "appcast already has X". It prints the remaining commands with the real
version and paths instead; paste them from the repo root.

## Gotchas learned the hard way

- **notarytool takes a zip, not a .app.** The script zips, submits, then
  staples the .app and re-zips for distribution.
- **The mic dies silently** in a hardened-runtime build without the
  `com.apple.security.device.audio-input` entitlement. It's in
  `App/Bark.entitlements`; the verify step fails the release if it's missing.
- **Never pass `CODE_SIGN_IDENTITY` on the xcodebuild CLI**: it leaks into the
  SPM package targets, which then demand a development team. The archive stays
  ad-hoc; `-exportArchive` re-signs everything with Developer ID (cloud signing) per
  `ExportOptions.plist`.
- The Debug-only post-build deep re-sign in `project.yml` does not run for
  Release archives (guarded on `${CONFIGURATION}`), so it can't fight the
  export signing.

## Key management

- Public key is committed in `project.yml` (safe, public by design).
- The release signs with the private key file `~/.config/sparkle/oswald-ed25519.key` (chmod 600; Bark and Oswald share
  one key pair). The login keychain holds the same key, but an unattended run cannot read it. Back it up with:
  ```bash
  build/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys -x ~/bark-sparkle-private.pem
  ```
  Export outside the repo, store the PEM in 1Password, then delete the file. Re-import on a new machine with
  `generate_keys -f <file>`. Losing this key means shipped installs can never
  auto-update again (public key is baked into every released binary).
