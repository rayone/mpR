#!/usr/bin/env bash
# Builds mpR, raises its version, installs it to /Applications and checks the installed copy. "Done" in this project means
# this script finished: a change that is built but not installed has not been delivered.
#
#   ./deploy.command            patch bump (0.2.1 -> 0.2.2), build, install, verify
#   ./deploy.command minor      0.2.x -> 0.3.0
#   ./deploy.command major      0.x.y -> 1.0.0
#   MPR_DEPLOY_QUIT=1 ./deploy.command   quit a running mpR first (it is never quit otherwise)
#
# The marketing version lives in the VERSION file and is written only after the install has been verified, so a failed build or
# install does not use up a version. build.command still advances the build number on every successful build.
set -euo pipefail
IFS=$'\n\t'
cd "$(dirname "$0")"
DEST=/Applications/mpR.app
KIND="${1:-patch}"
plugin_pattern='mpR/plugins/[^ ]*/venv/bin/python'

current=$(tr -d '[:space:]' < VERSION 2>/dev/null || echo 0.2.0)
IFS=. read -r MAJ MIN PAT <<< "$current"
case "$KIND" in
  patch) PAT=$((PAT + 1)) ;;
  minor) MIN=$((MIN + 1)); PAT=0 ;;
  major) MAJ=$((MAJ + 1)); MIN=0; PAT=0 ;;
  *) echo "usage: deploy.command [patch|minor|major]" >&2; exit 2 ;;
esac
NEXT="$MAJ.$MIN.$PAT"
echo "==> Deploying mpR $current -> $NEXT"

# Quitting a running mpR needs MPR_DEPLOY_QUIT=1 (AGENTS.md gives that agreement in advance). Ask it to quit first. An open sheet or
# alert makes that request fail ("User canceled"), so after 20 s send SIGTERM, which skips `willTerminate`: then stop the workers
# it left behind. Only processes under the installed bundle are touched, never another app's. There is no SIGKILL.
if pgrep -x mpR >/dev/null; then
  if [ "${MPR_DEPLOY_QUIT:-0}" = 1 ]; then
    osascript -e 'tell application "mpR" to quit' >/dev/null 2>&1 || true
    for _ in $(seq 1 20); do pgrep -x mpR >/dev/null || break; sleep 1; done
    if pgrep -x mpR >/dev/null; then
      echo "mpR did not quit on request (a sheet or dialog is probably open); sending SIGTERM" >&2
      pkill -TERM -x mpR || true
      for _ in $(seq 1 10); do pgrep -x mpR >/dev/null || break; sleep 1; done
      pgrep -x mpR >/dev/null && { echo "mpR did not exit after SIGTERM; not replacing it" >&2; exit 1; }
      pkill -TERM -f "$plugin_pattern" 2>/dev/null || true
      sleep 1
    fi
  else
    echo "mpR is running. Quit it, or run MPR_DEPLOY_QUIT=1 ./deploy.command" >&2; exit 1
  fi
fi

VERSION="$NEXT" ./build.command
BUILT=mpR.app
BUILD=$(plutil -extract CFBundleVersion raw "$BUILT/Contents/Info.plist")

# Install beside the old copy and swap by rename, so an interrupted copy never leaves a half-written /Applications/mpR.app.
# `cp -c` clones on the same APFS volume (instant, no 3 GB of new writes); ditto is the fallback across volumes.
# The previous app is kept as mpR.app.old until every check below has passed. If anything fails, the trap puts it back.
installed=0
pid=""
rollback() {
  if [ "$installed" != 1 ]; then
    [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
    pkill -TERM -f "$plugin_pattern" 2>/dev/null || true
    rm -rf "$DEST"
    if [ -d "$DEST.old" ]; then
      mv "$DEST.old" "$DEST"
      echo "!! deploy failed: the previous mpR was restored to $DEST" >&2
    else
      echo "!! deploy failed: removed incomplete $DEST" >&2
    fi
  fi
  rm -rf "$DEST.new"
}
trap rollback EXIT
rm -rf "$DEST.new" "$DEST.old"
cp -cR "$BUILT" "$DEST.new" 2>/dev/null || ditto "$BUILT" "$DEST.new"
[ -d "$DEST" ] && mv "$DEST" "$DEST.old"
mv "$DEST.new" "$DEST"

# Verify the installed copy, not the one in the repository.
codesign --verify --deep --strict "$DEST"
got_version=$(plutil -extract CFBundleShortVersionString raw "$DEST/Contents/Info.plist")
got_build=$(plutil -extract CFBundleVersion raw "$DEST/Contents/Info.plist")
got_min=$(plutil -extract LSMinimumSystemVersion raw "$DEST/Contents/Info.plist")
[ "$got_version" = "$NEXT" ] && [ "$got_build" = "$BUILD" ] || { echo "installed version $got_version ($got_build), expected $NEXT ($BUILD)" >&2; exit 1; }
[ "$got_min" = "26.0" ] || { echo "installed minimum macOS is $got_min, expected 26.0" >&2; exit 1; }
cmp -s "$BUILT/Contents/MacOS/mpR" "$DEST/Contents/MacOS/mpR" || { echo "installed executable differs from the build" >&2; exit 1; }
[ -x "$DEST/Contents/Resources/uv" ] || { echo "installed bundle is missing Resources/uv" >&2; exit 1; }
for plugin in analyzer planr streamr pedalboard songbench; do
  [ -f "$DEST/Contents/Resources/plugins/$plugin/plugin.json" ] || { echo "installed bundle is missing plugin $plugin" >&2; exit 1; }
done
[ ! -d "$DEST/Contents/Resources/runtime" ] || { echo "installed bundle unexpectedly contains legacy Resources/runtime" >&2; exit 1; }

# Launch the installed app briefly: it must stay up, and nothing may start a plugin process (SongBench) on its own.
"$DEST/Contents/MacOS/mpR" >/dev/null 2>&1 & pid=$!
sleep 15
if ! kill -0 "$pid" 2>/dev/null; then echo "the installed app exited within 15 s" >&2; exit 1; fi
# A plugin runs as <root>/<id>/<version>/venv/bin/python3 with the relative argument src/plugin.py, so match the interpreter path.
# analyzeR may run at launch to analyse/backfill missing metrics, but SongBench / planR / streamR / Pedalboard may never start unprompted.
unexpected_plugin_pattern='mpR/plugins/(songbench|planr|streamr|pedalboard)/[^ ]*/venv/bin/python'
plugins=$({ pgrep -f "$unexpected_plugin_pattern" || true; } | wc -l | tr -d ' ')   # pgrep exits 1 when nothing matches, which pipefail would turn into a failure
rss=$(ps -o rss= -p "$pid" | awk '{printf "%d", $1 / 1024}')
# Quit the way a user would, so `willTerminate` and `NDJSONProcess.terminateAll` run; kill only if that does not work.
osascript -e 'tell application "mpR" to quit' >/dev/null 2>&1 || true
for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
if kill -0 "$pid" 2>/dev/null; then echo "!! mpR did not quit on request; killing it" >&2; kill "$pid" 2>/dev/null || true; fi
sleep 1
# After a normal quit no plugin process may be left behind (`library.plugins.stopAll()` runs on quit).
plugin_leftover=$({ pgrep -f "$plugin_pattern" || true; } | wc -l | tr -d ' ')
[ "$plugins" = 0 ] || { echo "a plugin process started on its own" >&2; exit 1; }
[ "$plugin_leftover" = 0 ] || { echo "a plugin process outlived the app ($plugin_leftover)" >&2; exit 1; }

# Every check passed: only now is the old copy deleted and the version recorded.
installed=1
rm -rf "$DEST.old"
printf '%s\n' "$NEXT" > VERSION
echo "Installed $DEST: mpR $got_version (build $got_build), macOS $got_min or later, launched fine (${rss} MB, no plugin process)."

# The checks above end by quitting the test copy. Relaunch, so the app is running when the deploy is reported done.
open "$DEST"
for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -x mpR >/dev/null && break; sleep 1; done
pgrep -x mpR >/dev/null || { echo "!! mpR did not relaunch" >&2; exit 1; }
echo "Relaunched: mpR pid $(pgrep -x mpR | head -1)."
