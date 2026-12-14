#!/bin/zsh
# Adds a notarized Holdfast for Mac zip to the Sparkle update feed.
#
#   Scripts/publish-mac-update.zsh build/mac-release/Holdfast-<version>-<build>.zip \
#       [--notes release-notes.html|.md] [--upload]
#
# 1. Checks the zip: Developer ID signature, notarization ticket, the public
#    EdDSA key from Config/SparklePublicEDKey.txt, an HTTPS feed URL, and a
#    build number higher than everything already in the feed (no downgrades).
# 2. Runs Sparkle's generate_appcast, which EdDSA-signs the zip and the feed.
#    The private key comes from the login Keychain (generate_keys' default), or
#    from HOLDFAST_SPARKLE_ED_KEY_FILE, which must be outside this repository.
# 3. With --upload, pushes the zip to the GitHub release "mac-<version>-<build>"
#    and then the appcast to the fixed "update-feed" release of the public
#    update repository (gh CLI, signed in with write access to it). Without it,
#    prints the files to upload by hand.
#
# Updates are hosted on GitHub Releases of the public source repository,
# because Sparkle sends no credentials. HOLDFAST_UPDATE_REPO names it (default
# TOOPRICEYY/Executive_Dysfunction); the app's compiled-in SUFeedURL must point
# at that repository's feed release, or the script refuses to publish. No
# release is marked "latest", and creating releases (and their tags) does not
# match the CI workflow's triggers (pushes to main, pull requests).
#
# Docs/AutoUpdates.md describes the whole release flow.
set -euo pipefail

ROOT="${0:A:h:h}"
REPO="${HOLDFAST_UPDATE_REPO:-TOOPRICEYY/Executive_Dysfunction}"
FEED_TAG="${HOLDFAST_UPDATE_FEED_TAG:-update-feed}"
FEED_DIR="${HOLDFAST_MAC_FEED_DIR:-$ROOT/build/update-feed/mac}"
DERIVED="${HOLDFAST_DERIVED_DATA:-$ROOT/build/mac-release/DerivedData}"
SPARKLE_BIN="${HOLDFAST_SPARKLE_BIN:-$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin}"
KEY_FILE="${HOLDFAST_SPARKLE_ED_KEY_FILE:-}"

die() { print -u2 "error: $*"; exit 1; }

ZIP="" NOTES="" UPLOAD=0
while (( $# )); do
  case "$1" in
    --upload) UPLOAD=1 ;;
    --notes) shift; NOTES="${1:-}"; [[ -f "$NOTES" ]] || die "release notes not found: $NOTES" ;;
    -*) die "unknown option: $1" ;;
    *) [[ -z "$ZIP" ]] || die "only one zip per run"; ZIP="$1" ;;
  esac
  shift
done
[[ -n "$ZIP" && -f "$ZIP" ]] || die "usage: ${0:t} Holdfast-<version>-<build>.zip [--notes file] [--upload]"
ZIP="${ZIP:A}"
[[ "${ZIP:t}" == Holdfast-*-*.zip ]] || die "expected the zip from release-mac-developer-id.zsh, got ${ZIP:t}"

for tool in generate_appcast sign_update; do
  [[ -x "$SPARKLE_BIN/$tool" ]] || die "$tool not found in $SPARKLE_BIN (build once, or set HOLDFAST_SPARKLE_BIN)"
done

SIGNING_ARGS=()
if [[ -n "$KEY_FILE" ]]; then
  [[ -f "$KEY_FILE" ]] || die "HOLDFAST_SPARKLE_ED_KEY_FILE does not exist: $KEY_FILE"
  [[ "${KEY_FILE:A}" != "$ROOT"/* ]] || die "the private key file must live outside the repository"
  [[ "$(stat -f '%Lp' "$KEY_FILE")" == ?00 ]] || die "chmod 600 $KEY_FILE (it is readable by others)"
  SIGNING_ARGS=(--ed-key-file "$KEY_FILE")
fi

SPARKLE_KEY="$(tr -d '[:space:]' < "$ROOT/Config/SparklePublicEDKey.txt")"
[[ "$SPARKLE_KEY" != HOLDFAST_SPARKLE_PUBLIC_KEY_NOT_SET ]] || die "Config/SparklePublicEDKey.txt still holds the placeholder"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
ditto -x -k "$ZIP" "$WORK"
APP="$WORK/Holdfast.app"
[[ -d "$APP" ]] || die "the zip must contain exactly Holdfast.app at its root"
[[ "$(ls -A "$WORK")" == Holdfast.app ]] || die "the zip contains more than Holdfast.app"

print "==> Checking the signed, notarized app"
codesign --verify --deep --strict "$APP"
spctl --assess --type execute "$APP" || die "Gatekeeper rejects the app (not notarized?)"
xcrun stapler validate "$APP" >/dev/null || die "no stapled notarization ticket"
plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true; }
INFO="$APP/Contents/Info.plist"
VERSION="$(plist_value "$INFO" CFBundleShortVersionString)"
BUILD="$(plist_value "$INFO" CFBundleVersion)"
FEED_URL="$(plist_value "$INFO" SUFeedURL)"
[[ "$BUILD" == <-> ]] || die "CFBundleVersion must be a whole number, got '$BUILD'"
[[ "$(plist_value "$INFO" SUPublicEDKey)" == "$SPARKLE_KEY" ]] || die "SUPublicEDKey in the app differs from Config/SparklePublicEDKey.txt"
[[ "$FEED_URL" == https://* ]] || die "SUFeedURL must be https, got '$FEED_URL'"
FEED_NAME="${FEED_URL:t}"
[[ "$FEED_URL" == "https://github.com/$REPO/releases/download/$FEED_TAG/$FEED_NAME" ]] \
  || die "the app reads its feed from $FEED_URL, but this run would publish to release $FEED_TAG of $REPO; set HOLDFAST_UPDATE_REPO to match, or fix HOLDFAST_SPARKLE_FEED_URL and rebuild"
FILTER_INFO="$APP/Contents/Library/SystemExtensions/com.GabrielPrice.ExecutiveDysfunction.WebFilter.systemextension/Contents/Info.plist"
[[ "$(plist_value "$FILTER_INFO" CFBundleVersion)" == "$BUILD" ]] || die "web filter build differs from the app build"

mkdir -p "$FEED_DIR"
FEED="$FEED_DIR/$FEED_NAME"
if [[ ! -f "$FEED" ]]; then
  print "==> Fetching the published feed $FEED_URL"
  code="$(curl -sSL -o "$WORK/feed.xml" -w '%{http_code}' "$FEED_URL" || true)"
  case "$code" in
    200) mv "$WORK/feed.xml" "$FEED" ;;
    404) print "No feed published yet; starting a new one." ;;
    *) die "could not fetch $FEED_URL (HTTP $code); refusing to publish without the existing feed" ;;
  esac
fi

RELEASE_TAG="mac-$VERSION-$BUILD"
# Refuse an older build: Sparkle would not offer it anyway, and a lower build
# here usually means the wrong zip. The same build is accepted only as a resume
# (a dry run followed by --upload, or a retried upload): the feed's item must
# carry this exact zip, proven by its length and its EdDSA signature (Ed25519
# is deterministic, so identical bytes give an identical signature).
RESUME=0
if [[ -f "$FEED" ]]; then
  latest="$(grep -oE '<sparkle:version>[0-9]+</sparkle:version>|sparkle:version="[0-9]+"' "$FEED" \
    | grep -oE '[0-9]+' | sort -n | tail -1 || true)"
  if [[ -n "$latest" ]] && (( BUILD < latest )); then
    die "build $BUILD is older than build $latest already in $FEED_NAME"
  elif [[ -n "$latest" ]] && (( BUILD == latest )); then
    item="$(awk -v b="<sparkle:version>$BUILD</sparkle:version>" \
      '/<item>/ {buf = ""; s = 1} s {buf = buf $0 "\n"} /<\/item>/ {if (s && index(buf, b)) printf "%s", buf; s = 0}' "$FEED")"
    signature="$("$SPARKLE_BIN/sign_update" "${SIGNING_ARGS[@]}" -p "$ZIP")"
    [[ -n "$signature" \
      && "$item" == *"<sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>"* \
      && "$item" == *"/$RELEASE_TAG/${ZIP:t}\""* \
      && "$item" == *"length=\"$(stat -f '%z' "$ZIP")\""* \
      && "$item" == *"sparkle:edSignature=\"$signature\""* ]] \
      || die "build $BUILD is already in $FEED_NAME with a different archive; bump CURRENT_PROJECT_VERSION"
    RESUME=1
    print "Build $BUILD is already in $FEED_NAME with this exact zip; resuming."
  fi
fi

if (( ! RESUME )); then
  # generate_appcast reads every archive in the folder; keep only this one.
  find "$FEED_DIR" -maxdepth 1 -type f \( -name '*.zip' -o -name '*.html' -o -name '*.md' \) -delete
  cp "$ZIP" "$FEED_DIR/"
  if [[ -n "$NOTES" ]]; then
    cp "$NOTES" "$FEED_DIR/${ZIP:t:r}.${NOTES:e}"
  fi

  print "==> Signing the update and the feed"
  "$SPARKLE_BIN/generate_appcast" "${SIGNING_ARGS[@]}" \
    --download-url-prefix "https://github.com/$REPO/releases/download/$RELEASE_TAG/" \
    --link "https://github.com/$REPO/releases" \
    --maximum-deltas 0 \
    ${NOTES:+--embed-release-notes} \
    "$FEED_DIR"
fi
[[ -f "$FEED" ]] || die "generate_appcast did not write $FEED"
grep -Fq "<sparkle:version>$BUILD</sparkle:version>" "$FEED" || die "the new build is missing from $FEED_NAME"
grep -Fq 'sparkle:edSignature=' "$FEED" || die "the feed has no EdDSA enclosure signature"
grep -Fq 'url="http://' "$FEED" && die "the feed contains a plain-http URL"
"$SPARKLE_BIN/sign_update" "${SIGNING_ARGS[@]}" --verify "$FEED" || die "the feed signature does not verify"

if (( ! UPLOAD )); then
  print "\nReady. Upload, in this order:"
  print "  1. ${ZIP:t}  ->  release $RELEASE_TAG of $REPO"
  print "  2. $FEED  ->  release $FEED_TAG (replacing $FEED_NAME)"
  print "Or re-run with --upload (safe to repeat for the same zip)."
  exit 0
fi

command -v gh >/dev/null || die "--upload needs the gh CLI"
print "==> Uploading ${ZIP:t} to $RELEASE_TAG"
if gh release view "$RELEASE_TAG" -R "$REPO" >/dev/null 2>&1; then
  gh release upload "$RELEASE_TAG" "$ZIP" -R "$REPO" --clobber
else
  gh release create "$RELEASE_TAG" "$ZIP" -R "$REPO" --title "Holdfast for Mac $VERSION ($BUILD)" --latest=false \
    --notes "Developer ID signed and notarized. Installed copies update through Sparkle."
fi
print "==> Publishing $FEED_NAME to $FEED_TAG"
if ! gh release view "$FEED_TAG" -R "$REPO" >/dev/null 2>&1; then
  gh release create "$FEED_TAG" -R "$REPO" --title "Update feed" --latest=false \
    --notes "Signed Sparkle/WinSparkle appcasts. Do not delete: installed apps read their updates from here."
fi
gh release upload "$FEED_TAG" "$FEED" -R "$REPO" --clobber
print "\nPublished Holdfast $VERSION ($BUILD). Feed: $FEED_URL"
