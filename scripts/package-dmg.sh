#!/bin/sh
# Build a drag-and-drop disk image for the standalone native server.
#
# Ad-hoc signed by default. For a release, set:
#   USEUI_SIGN_IDENTITY        "Developer ID Application: Name (TEAMID)"; signs with hardened runtime
#   USEUI_NOTARY_PROFILE       a `notarytool store-credentials` profile; notarizes and staples the image
#   USEUI_STORE_EXTENSION_ID   the Chrome Web Store item ID; Setup offers "Add to Chrome"
set -eu
identity=${USEUI_SIGN_IDENTITY:--}
notary_profile=${USEUI_NOTARY_PROFILE:-}
store_extension_id=${USEUI_STORE_EXTENSION_ID:-}
if [ -n "$notary_profile" ] && [ "$identity" = - ]; then
  printf '%s\n' "Notarization needs a Developer ID: set USEUI_SIGN_IDENTITY too." >&2
  exit 1
fi

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
output=${1:-"$root/.artifacts/dmg-dist"}
mkdir -p "$output"
output=$(CDPATH= cd -- "$output" && pwd)
version=$(sed -n 's/^version = "\([^"]*\)"/\1/p' "$root/crates/useui-host/Cargo.toml")
image_name="useui-$version-macos-universal.dmg"
image="$output/$image_name"
if [ -e "$image" ] || [ -e "$image.sha256" ]; then
  printf '%s\n' "Review image already exists; use a new output directory: $image" >&2
  exit 1
fi

temporary=$(mktemp -d "$output/.dmg-package.XXXXXX")
trap 'rm -rf -- "$temporary"' EXIT
trap 'exit 1' HUP INT TERM
sh "$root/scripts/package-native.sh" "$temporary"
native_name="useui-native-$version-macos-universal"
tar -xzf "$temporary/$native_name.tar.gz" -C "$temporary"
native="$temporary/$native_name"

stage="$temporary/image"
app_name="UseUI"
bundle="$stage/$app_name.app"
executables="$bundle/Contents/MacOS"
resources="$bundle/Contents/Resources"
mkdir -p "$executables" "$resources"
install -m 755 "$native/bin/useui" "$native/bin/useui-runtime" "$executables/"
install -m 644 "$native/LICENSE" "$resources/LICENSE"
install -m 644 "$native/manifest.json" "$resources/native-manifest.json"
skill=useui
mkdir -p "$resources/skills/$skill"
install -m 644 "$root/skills/$skill/SKILL.md" "$resources/skills/$skill/SKILL.md"
if [ -d "$root/extension/chromium" ]; then
  mkdir -p "$resources/browser-extension"
  cp -R "$root/extension/chromium/." "$resources/browser-extension/"
fi
icon_source="$root/brand/app-icon.png"
iconset="$temporary/AppIcon.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
  retina=$((size * 2))
  /usr/bin/sips -z "$size" "$size" "$icon_source" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  /usr/bin/sips -z "$retina" "$retina" "$icon_source" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns "$iconset" -o "$resources/AppIcon.icns"

plist="$bundle/Contents/Info.plist"
install -m 644 "$root/packaging/macos/Info.plist" "$plist"
/usr/bin/plutil -insert CFBundleShortVersionString -string "$version" "$plist"
/usr/bin/plutil -insert CFBundleVersion -string "$version" "$plist"
if [ -n "$store_extension_id" ]; then
  /usr/bin/plutil -insert UseUIStoreExtensionID -string "$store_extension_id" "$plist"
fi
/usr/bin/plutil -lint "$plist"

for architecture in arm64 x86_64; do
  xcrun --sdk macosx swiftc -O -parse-as-library -target "$architecture-apple-macosx13.0" \
    "$root/packaging/macos/Setup.swift" "$root"/packaging/macos/SetupCore/*.swift -o "$temporary/useui-setup-$architecture"
done
xcrun lipo -create "$temporary/useui-setup-arm64" "$temporary/useui-setup-x86_64" -output "$executables/useui-setup"
setup_architectures=$(xcrun lipo -archs "$executables/useui-setup")
case "$setup_architectures" in
  "arm64 x86_64"|"x86_64 arm64") ;;
  *)
    printf '%s\n' "Unexpected setup architectures: $setup_architectures" >&2
    exit 1 ;;
esac
# A Developer ID gives UseUI a stable identity, so macOS keeps its permissions across updates.
if [ "$identity" = - ]; then
  sign() { codesign --force --sign - --timestamp=none "$@"; }
else
  sign() { codesign --force --sign "$identity" --timestamp --options runtime "$@"; }
fi
for binary in useui useui-runtime; do
  sign --identifier "com.johnoba.useui.$binary" "$executables/$binary"
done
sign "$bundle"
codesign --verify --deep --strict --all-architectures "$bundle"

ln -s /Applications "$stage/Applications"
hdiutil create -srcfolder "$stage" -volname "$app_name" -fs HFS+ -format UDZO "$temporary/$image_name"
if [ "$identity" != - ]; then
  codesign --force --sign "$identity" --timestamp "$temporary/$image_name"
fi
if [ -n "$notary_profile" ]; then
  xcrun notarytool submit "$temporary/$image_name" --keychain-profile "$notary_profile" --wait \
    --output-format json > "$temporary/notary.json"
  python3 -c 'import json, sys; result = json.load(open(sys.argv[1])); print("Notarization:", result["status"], result["id"]); sys.exit(result["status"] != "Accepted")' "$temporary/notary.json"
  xcrun stapler staple "$temporary/$image_name"
  spctl --assess --type open --context context:primary-signature --verbose "$temporary/$image_name"
fi
hdiutil verify "$temporary/$image_name"
(
  cd "$temporary"
  shasum -a 256 "$image_name" > "$image_name.sha256"
)
mv "$temporary/$image_name" "$temporary/$image_name.sha256" "$output/"
printf '%s\n' "$image"
