#!/bin/sh
# Build the Chrome Web Store upload: the Chromium extension without its manifest `key`.
# The store rejects `key` and signs the item with its own, so the listed extension gets a new ID.
# After the first upload, build the app with USEUI_STORE_EXTENSION_ID set to that ID.
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
output=${1:-"$root/.artifacts/extension-dist"}
mkdir -p "$output"
output=$(CDPATH= cd -- "$output" && pwd)
version=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' "$root/extension/chromium/manifest.json")
archive="$output/useui-extension-$version.zip"
if [ -e "$archive" ]; then
  printf '%s\n' "Extension archive already exists; use a new output directory: $archive" >&2
  exit 1
fi

temporary=$(mktemp -d "$output/.extension-package.XXXXXX")
trap 'rm -rf -- "$temporary"' EXIT HUP INT TERM
cp -R "$root/extension/chromium/." "$temporary/"
python3 - "$temporary/manifest.json" <<'PY'
import json, sys
path = sys.argv[1]
manifest = json.load(open(path))
manifest.pop("key")
open(path, "w").write(json.dumps(manifest, indent=2) + "\n")
PY
(cd "$temporary" && COPYFILE_DISABLE=1 zip -qrX "$archive" . -x '.*')
printf '%s\n' "$archive"
