#!/usr/bin/env bash
# Builds mpR.app and packs it into dist/mpR-<version>.dmg (drag-to-Applications layout).
# It does not install, launch or touch user data: the point of the image is a clean-install test.
# The DMG is verified by mounting it read-only and checking the signature, version and that the lean bundle carries no
# Python environment, model weights or user data.
set -euo pipefail
IFS=$'\n\t'
cd "$(dirname "$0")"

./build.command

version=$(plutil -extract CFBundleShortVersionString raw mpR.app/Contents/Info.plist)
build=$(plutil -extract CFBundleVersion raw mpR.app/Contents/Info.plist)
dmg="dist/mpR-${version}.dmg"
stage=$(mktemp -d)
mount_point=""
cleanup() {
  if [ -n "${mount_point:-}" ]; then hdiutil detach "$mount_point" -quiet 2>/dev/null || true; fi
  rm -rf "$stage"
}
trap cleanup EXIT

mkdir -p dist
rm -f "$dmg"
cp -R mpR.app "$stage/mpR.app"
ln -s /Applications "$stage/Applications"
hdiutil create -volname "mpR ${version}" -srcfolder "$stage" -format UDZO -fs APFS -ov "$dmg" >/dev/null

# Verify the image itself, not the staging copy.
hdiutil verify "$dmg" >/dev/null
mount_point=$(hdiutil attach "$dmg" -readonly -nobrowse -noverify | awk -F'\t' '/\/Volumes\//{print $NF}' | tail -n 1)
[ -n "$mount_point" ] && [ -d "$mount_point" ] || { echo "DMG failed to mount cleanly" >&2; exit 1; }
app="$mount_point/mpR.app"
codesign --verify --deep --strict "$app"
got_version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
got_build=$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")
[ "$got_version" = "$version" ] && [ "$got_build" = "$build" ] || { echo "DMG holds $got_version ($got_build), expected $version ($build)" >&2; exit 1; }
[ -x "$app/Contents/Resources/uv" ] || { echo "DMG bundle is missing Resources/uv" >&2; exit 1; }
for plugin in analyzer planr streamr pedalboard songbench; do
  [ -f "$app/Contents/Resources/plugins/$plugin/plugin.json" ] || { echo "DMG bundle is missing plugin $plugin" >&2; exit 1; }
done
if find "$app" \( -name venv -o -name '*.onnx' -o -name '*.sqlite' -o -name '*.safetensors' -o -name '*.ckpt' \) | grep -q .; then
  echo "DMG bundle contains an environment, weights or database; it must stay lean" >&2
  exit 1
fi
size=$(du -sh "$dmg" | awk '{print $1}')
shasum -a 256 "$dmg" | tee "${dmg}.sha256"
echo "Built $dmg: mpR $version (build $build), $size, signature and contents verified."
