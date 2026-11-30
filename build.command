#!/usr/bin/env bash
# Builds mpR.app with swiftc only (no Xcode project, no packages).
# The bundle is assembled in a staging folder and replaces the existing app only after it is signed and verified,
# so a failed build leaves the previous mpR.app and the build counter untouched.
set -euo pipefail
IFS=$'\n\t'
cd "$(dirname "$0")"
# The marketing version comes from the VERSION file (raised by ./deploy.command), unless VERSION is set in the environment.
APP=mpR.app VERSION="${VERSION:-$(tr -d '[:space:]' < VERSION 2>/dev/null || echo 0.2.0)}"
STAGE=".build-staging/$APP"
trap 'rm -rf .build-staging' EXIT
# CFBundleVersion: a strictly increasing integer that advances on EVERY successful build, so the
# installed app's version always changes and LaunchServices/About never shows a stale build.
# Persists in .build-number (gitignored); export BUILD to override (e.g. CI from a run number).
# Apple requires CFBundleVersion to be 1-3 period-separated integers, so no SHA goes here.
BUILD_COUNTER_FILE=".build-number"
WRITE_COUNTER=0
if [ -z "${BUILD:-}" ]; then
  _prev=0
  [ -f "$BUILD_COUNTER_FILE" ] && _prev=$(tr -cd '0-9' < "$BUILD_COUNTER_FILE")
  [ -z "$_prev" ] && _prev=0
  BUILD=$((_prev + 1)); WRITE_COUNTER=1
fi
# Source provenance for traceability (not in CFBundleVersion, which cannot hold a SHA):
# git short SHA plus a dirty flag, or "nogit" outside a checkout.
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  SCM_REVISION=$(git rev-parse --short HEAD 2>/dev/null || echo nogit)
  [ -n "$(git status --porcelain 2>/dev/null)" ] && SCM_REVISION="${SCM_REVISION}-dirty"
else
  SCM_REVISION="nogit"
fi
echo "==> Building mpR $VERSION (build $BUILD, rev $SCM_REVISION)"
rm -rf .build-staging && mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
swift_files=()
while IFS= read -r file; do swift_files+=("$file"); done < <(find Sources -name '*.swift' | sort)
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/mpr-clang-cache}"
swiftc -disable-sandbox -parse-as-library -O -target arm64-apple-macos26.0 \
  "${swift_files[@]}" -o "$STAGE/Contents/MacOS/mpR"
cp Resources/AppIcon.icns "$STAGE/Contents/Resources/"
# Lean native app: zero bundled Python runtimes or models. Only lightweight plugin scaffolds + uv ship inside mpR.app;
# each plugin provisions its own cached environment and pinned weights on first use (docs/PLUGINS.md).
rsync -a --exclude '__pycache__' --exclude '*.pyc' --exclude 'tests/' Resources/plugins/ "$STAGE/Contents/Resources/plugins/"
cp LICENSE THIRD_PARTY_NOTICES.md "$STAGE/Contents/Resources/"
if command -v uv >/dev/null 2>&1; then
  cp "$(command -v uv)" "$STAGE/Contents/Resources/uv"
  cp Resources/uv-LICENSE-MIT Resources/uv-LICENSE-APACHE "$STAGE/Contents/Resources/"
else
  echo "FAIL: uv is required to bundle Resources/uv for plugin installation." >&2
  exit 1
fi
cat > "$STAGE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>mpR</string>
<key>CFBundleIdentifier</key><string>mpr</string>
<key>CFBundleName</key><string>mpR</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$BUILD</string>
<key>SCMRevision</key><string>$SCM_REVISION</string>
<key>LSApplicationCategoryType</key><string>public.app-category.music</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>mpR discovers the AirPlay, DLNA, Google Cast and HEOS receivers you choose and streams the current mix to them.</string>
<key>NSMicrophoneUsageDescription</key><string>mpR optionally listens to a brief test chirp from your network receiver to calibrate exact audio-visual sync.</string>
</dict></plist>
EOF
codesign --force --deep --sign - "$STAGE"
codesign --verify --deep --strict "$STAGE"
# Publish: only now is the previous app replaced and the counter advanced.
rm -rf "$APP" && mv "$STAGE" "$APP"
[ "$WRITE_COUNTER" = 1 ] && printf '%s\n' "$BUILD" > "$BUILD_COUNTER_FILE"
echo "Built $APP ($VERSION build $BUILD, rev $SCM_REVISION)"
