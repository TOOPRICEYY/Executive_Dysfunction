#!/bin/zsh
# Double-click this file in Finder, or run it from Terminal, to build and
# install Holdfast locally. It intentionally does not launch Holdfast or alter
# Network Extension enforcement state after installation.
#
# It installs a Debug build. It refuses to replace a Developer ID (notarized)
# install unless run with --replace-developer-id.

set -euo pipefail

PROJECT_ROOT="${0:A:h}"
PROJECT_FILE="$PROJECT_ROOT/Holdfast.xcodeproj"
DERIVED_DATA_PATH="${HOLDFAST_DERIVED_DATA:-$PROJECT_ROOT/.build/Holdfast}"
BUILT_APP="$DERIVED_DATA_PATH/Build/Products/Debug/Holdfast.app"
INSTALLED_APP="/Applications/Holdfast.app"
STAGED_APP="/Applications/.Holdfast-staged.app"
PREVIOUS_APP="/Applications/.Holdfast-previous.app"
REPLACE_DEVELOPER_ID=0
[[ "${1:-}" == "--replace-developer-id" ]] && REPLACE_DEVELOPER_ID=1

# Runs a command that changes /Applications, with sudo only when needed.
as_installer() { if [[ -w /Applications ]]; then "$@"; else sudo "$@"; fi; }

print "\n==> Preparing Holdfast"
cd "$PROJECT_ROOT"

if [[ -d "$INSTALLED_APP" ]] && (( ! REPLACE_DEVELOPER_ID )); then
  signature=$(codesign -dvv "$INSTALLED_APP" 2>&1 || true)
  if grep -q '^Authority=Developer ID Application' <<< "$signature"; then
    print -u2 "The installed Holdfast is a Developer ID release. Installing this Debug build"
    print -u2 "would replace its signature and entitlements. Nothing was changed."
    print -u2 "Run again with --replace-developer-id to replace it anyway."
    exit 1
  fi
fi

print "\n==> Building the shared interface"
(cd "$PROJECT_ROOT/SharedUI" && { [[ -d node_modules && ! package-lock.json -nt node_modules ]] || npm ci; } && npm run build)

if [[ -f "$PROJECT_ROOT/project.yml" ]]; then
  if command -v xcodegen >/dev/null 2>&1; then
    print "\n==> Regenerating Xcode project"
    xcodegen generate
  elif [[ ! -d "$PROJECT_FILE" ]]; then
    print -u2 "xcodegen is not installed and $PROJECT_FILE does not exist. Install xcodegen and try again."
    exit 1
  else
    print "\n==> Note: xcodegen not found in PATH; using existing Holdfast.xcodeproj"
  fi
fi

print "\n==> Building signed Debug app"
xcodebuild \
  -project "$PROJECT_FILE" \
  -scheme HoldfastMac \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath "$DERIVED_DATA_PATH" \
  build

if [[ ! -d "$BUILT_APP" ]]; then
  print -u2 "Build completed but the app bundle was not found at: $BUILT_APP"
  exit 1
fi

# Refuse an invalid build before touching the user's installed copy.
codesign --verify --deep --strict "$BUILT_APP"

print "\n==> Installing into /Applications"
[[ -w /Applications ]] || print "Administrator permission is needed to write to /Applications."
# Copy beside the installed app, verify the copy, then swap, so the installed
# app is never a mix of old and new files (ditto into a bundle keeps stale ones).
as_installer rm -rf "$STAGED_APP" "$PREVIOUS_APP"
as_installer ditto "$BUILT_APP" "$STAGED_APP"
codesign --verify --deep --strict "$STAGED_APP"
[[ -d "$INSTALLED_APP" ]] && as_installer mv "$INSTALLED_APP" "$PREVIOUS_APP"
if ! as_installer mv "$STAGED_APP" "$INSTALLED_APP"; then
  [[ -d "$PREVIOUS_APP" ]] && as_installer mv "$PREVIOUS_APP" "$INSTALLED_APP"
  print -u2 "Could not move the new build into place; the previous app was restored."
  exit 1
fi
as_installer rm -rf "$PREVIOUS_APP"

print "\n==> Verifying installed app"
codesign --verify --deep --strict "$INSTALLED_APP"
BUILD_NUMBER=$(defaults read "$INSTALLED_APP/Contents/Info" CFBundleVersion)

print "\nHoldfast build $BUILD_NUMBER is installed at: $INSTALLED_APP"
print "Holdfast was not launched and web enforcement was not changed."
