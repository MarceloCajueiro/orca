#!/bin/bash
# Keeps the personal branch local/inbox-plus-folders current with stablyai/orca main plus the two
# feature PRs (stablyai/orca#49391 inbox, stablyai/orca#51041 folders), pushes it to the fork,
# rebuilds the macOS app and swaps it into ~/Applications.
#
# Usage: scripts/local/update-inbox-plus-folders.sh [--force-build] [--no-push]
# Safe to run on a schedule: it holds a lock, stops on any merge conflict (nothing is changed then),
# and never replaces the app while it is running (it stages the new build next to it instead).
#
# Invariant: the app ships WITHOUT out/orcad-template, so it can never deploy or update the orcad
# server on a remote host (bundledManagedOrcadVersion() -> null -> 'no-template' skip). It reuses
# whatever server the official Orca installed there. The script refuses to install a build that
# contains Resources/orcad-template.
set -euo pipefail

BRANCH=local/inbox-plus-folders
INBOX_REF=refs/remotes/origin/feat/bots-needs-you-inbox
# Outside refs/remotes/upstream/*: fetch.prune would delete a PR ref kept there.
FOLDERS_REF=refs/local/pr-51041
APP_NAME="Orca Inbox+Folders"
APP_DIR="$HOME/Applications"
APP="$APP_DIR/$APP_NAME.app"
LOG_DIR="$HOME/Library/Logs"
LOG="$LOG_DIR/orca-inbox-plus-folders-update.log"
LOCK="${TMPDIR:-/tmp}/orca-inbox-plus-folders-update.lock"

FORCE_BUILD=0
PUSH=1
for arg in "$@"; do
  case "$arg" in
    --force-build) FORCE_BUILD=1 ;;
    --no-push) PUSH=0 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done

REPO=$(cd "$(dirname "$0")/../.." && pwd)
cd "$REPO"
mkdir -p "$LOG_DIR"
exec > >(tee -a "$LOG") 2>&1
echo "=== $(date '+%Y-%m-%d %H:%M:%S') update start ($REPO)"

notify() {
  /usr/bin/osascript -e "display notification \"$1\" with title \"Orca Inbox+Folders\"" >/dev/null 2>&1 || true
}
fail() {
  echo "FAILED: $1"
  notify "Update failed: $1"
  exit 1
}

# The lock holds the owner's PID so a crashed run cannot block every later one.
if ! mkdir "$LOCK" 2>/dev/null; then
  holder=$(cat "$LOCK/pid" 2>/dev/null || true)
  if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then
    echo "another update is running (pid $holder); exiting"
    exit 0
  fi
  echo "removing stale lock from pid ${holder:-unknown}"
  rm -rf "$LOCK"
  mkdir "$LOCK"
fi
echo $$ > "$LOCK/pid"
trap 'rm -rf "$LOCK"' EXIT

app_running() {
  ps -axo command | grep -F -- "$APP/Contents/MacOS/Orca" | grep -vqF grep
}

# This Mac's pnpm version switch can fail with ENOEXEC inside nested package scripts, so pin the
# packageManager version first on PATH for the whole run whenever it is installed.
pnpm_version=$(node -p "require('./package.json').packageManager.split('@')[1].split('+')[0]")
if [ -f "$HOME/Library/pnpm/.tools/pnpm/$pnpm_version/node_modules/pnpm/bin/pnpm.mjs" ]; then
  pnpm_shim_dir=$(mktemp -d)
  printf '#!/bin/sh\nexec node "%s" "$@"\n' \
    "$HOME/Library/pnpm/.tools/pnpm/$pnpm_version/node_modules/pnpm/bin/pnpm.mjs" > "$pnpm_shim_dir/pnpm"
  chmod +x "$pnpm_shim_dir/pnpm"
  export PATH="$pnpm_shim_dir:$PATH"
fi
pnpm --version >/dev/null 2>&1 || fail "no working pnpm"
pnpm_cmd() { pnpm "$@"; }

[ "$(git rev-parse --abbrev-ref HEAD)" = "$BRANCH" ] || fail "checkout is not on $BRANCH"
[ -z "$(git status --porcelain --untracked-files=no)" ] || fail "checkout has uncommitted changes"

# A build takes ~20 minutes of most cores; skip when the Mac is already busy.
cores=$(sysctl -n hw.ncpu)
load=$(sysctl -n vm.loadavg | awk '{print int($2)}')
if [ "$load" -gt "$cores" ] && [ "$FORCE_BUILD" = 0 ]; then
  echo "load $load > $cores cores; skipping this run"
  exit 0
fi

echo "--- fetch"
git fetch --quiet upstream main
git fetch --quiet origin feat/bots-needs-you-inbox
git fetch --quiet --no-prune upstream "+pull/51041/head:$FOLDERS_REF"

before=$(git rev-parse HEAD)
# A run that fails must not leave unbuilt merges on the branch: go back to where it started.
undo_merges() {
  if [ "$(git rev-parse HEAD)" != "$before" ]; then
    echo "resetting $BRANCH to $before"
    git reset --hard --quiet "$before"
  fi
}
for ref in upstream/main "$INBOX_REF" "$FOLDERS_REF"; do
  git rev-parse --verify --quiet "$ref^{commit}" >/dev/null || { undo_merges; fail "missing ref $ref after fetch"; }
  if git merge-base --is-ancestor "$ref" HEAD; then
    continue
  fi
  echo "--- merge $ref"
  if ! git -c merge.conflictstyle=zdiff3 merge --no-ff --no-edit "$ref"; then
    git diff --name-only --diff-filter=U | sed 's/^/  conflict: /'
    git merge --abort
    undo_merges
    fail "merge conflict with $ref; resolve it by hand (hunk by hunk) and rerun"
  fi
done
after=$(git rev-parse HEAD)
echo "HEAD $before -> $after"

built_sha=""
if [ -d "$APP" ]; then
  built_sha=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null | sed -E 's/.*\.([0-9a-f]{12})$/\1/' || true)
fi
short=$(git rev-parse --short=12 HEAD)
if [ "$built_sha" = "$short" ] && [ "$FORCE_BUILD" = 0 ]; then
  echo "app already built from $short; nothing to do"
  exit 0
fi

echo "--- install"
pnpm_cmd install --frozen-lockfile
pnpm_cmd -C mobile install --frozen-lockfile

# Newer than every release so far, older than the next one: the code is main, ahead of the latest tag.
latest=$(git ls-remote --tags --refs upstream 'v1.*' | sed -E 's#.*refs/tags/v##' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1)
next=$(echo "$latest" | awk -F. '{print $1"."$2"."($3+1)}')
export ORCA_LOCAL_BUILD_VERSION="$next-local.$(date +%s).$short"
export ORCA_BUILD_COMMIT="$short"
export CSC_IDENTITY_AUTO_DISCOVERY=false
unset ORCA_ORCAD_TEMPLATE_PATH
echo "--- build $ORCA_LOCAL_BUILD_VERSION"
rm -rf out/orcad-template dist/mac-arm64
if ! pnpm_cmd build:unpack; then
  undo_merges
  fail "build failed (see $LOG)"
fi

BUILT=dist/mac-arm64/Orca.app
[ -d "$BUILT" ] || { undo_merges; fail "no $BUILT after the build"; }
if [ -e "$BUILT/Contents/Resources/orcad-template" ] ||
  pnpm_cmd exec asar list "$BUILT/Contents/Resources/app.asar" | grep -q 'orcad-template'; then
  undo_merges
  fail "build contains an orcad template; refusing (it could deploy or update remote servers)"
fi

echo "--- stage and sign"
STAGED="$APP_DIR/$APP_NAME.next.app"
rm -rf "$STAGED"
mkdir -p "$APP_DIR"
ditto "$BUILT" "$STAGED"
codesign --force --deep --sign - --entitlements resources/build/entitlements.mac.plist "$STAGED"
codesign --verify --deep --strict "$STAGED" || fail "staged app fails codesign verification"

if app_running; then
  echo "app is running; new build staged at $STAGED (quit the app and rerun to swap)"
  notify "New build ready; quit Orca Inbox+Folders and rerun the updater to install it"
else
  rm -rf "$APP_DIR/$APP_NAME.prev.app"
  [ -d "$APP" ] && mv "$APP" "$APP_DIR/$APP_NAME.prev.app"
  mv "$STAGED" "$APP"
  echo "installed $APP ($ORCA_LOCAL_BUILD_VERSION); previous kept at $APP_DIR/$APP_NAME.prev.app"
  notify "Updated to $short"
fi

if [ "$PUSH" = 1 ] && [ "$(git rev-parse "origin/$BRANCH" 2>/dev/null)" != "$after" ]; then
  echo "--- push $BRANCH to origin"
  git push origin "$BRANCH:$BRANCH"
fi
echo "=== $(date '+%Y-%m-%d %H:%M:%S') update done ($short)"
