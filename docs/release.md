# Releasing UseUI

A release build is signed with a Developer ID and notarized. That removes
Gatekeeper's "Open Anyway" step and gives UseUI a stable identity, so the
Accessibility and Screen Recording switches people turn on survive updates.
Ad-hoc builds still work for local review, but macOS treats each one as a new app.

## One-time setup

### Apple (Developer ID and notarization)

1. Join the [Apple Developer Program](https://developer.apple.com/programs/enroll/).
2. In Xcode › Settings › Accounts › Manage Certificates, add a
   **Developer ID Application** certificate. Check that it is in your keychain:

   ```sh
   security find-identity -v -p codesigning
   ```

3. Store notarization credentials in your keychain under a profile name. Use an
   [app-specific password](https://support.apple.com/102654) or an App Store
   Connect API key. `notarytool` asks for the secret; nothing goes in the repo.

   ```sh
   xcrun notarytool store-credentials useui --apple-id <apple-id> --team-id <team-id>
   ```

### Chrome Web Store

1. Register as a [Chrome Web Store developer](https://chrome.google.com/webstore/devconsole).
2. Build the upload. It drops the manifest `key`, which the store does not accept:

   ```sh
   sh scripts/package-extension.sh
   ```

3. Create a new item with `.artifacts/extension-dist/useui-extension-<version>.zip`,
   fill in the listing and the permission justifications, and submit it for review.
4. The store signs the item with its own key, so its extension ID differs from the
   unpacked ID (`gcamfcmoeboaikhohcgfangkkakdelga`). Note the store ID from the
   item's dashboard URL. Builds made with `USEUI_STORE_EXTENSION_ID` allow both IDs
   to start the native host, so the unpacked extension keeps working.

## Each release

```sh
USEUI_SIGN_IDENTITY="Developer ID Application: <name> (<team-id>)" \
USEUI_NOTARY_PROFILE=useui \
USEUI_STORE_EXTENSION_ID=<store-id> \
sh scripts/package-dmg.sh
```

The script signs `useui`, `useui-runtime`, `useui-setup` and the app with the
hardened runtime, signs the disk image, submits it to Apple, waits for
**Accepted**, staples the ticket and checks the image with `spctl`. It stops if
notarization fails; `notarytool log <id> --keychain-profile useui` shows why.

Bump `version` in `crates/useui-host/Cargo.toml` first. Publish the image under a
`native-v<version>` tag: Setup compares that tag with its own version and shows
**Version X available** when a newer one exists.

For a Web Store update, raise `version` in `extension/chromium/manifest.json`,
rebuild the upload and submit it from the item's dashboard.

## Not done yet

Setup only links to a new release. Installing updates in place (for example with
Sparkle) needs the Developer ID signature above, so that each update keeps the
same identity and permissions.
