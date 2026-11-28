#!/bin/zsh
# Adds Holdfast for Windows update packages to the WinSparkle feed. Runs on the
# Mac that holds the Sparkle EdDSA private key; WinSparkle accepts Sparkle's
# ed25519 signatures, so the same key and sign_update tool serve both apps.
#
#   Scripts/publish-windows-update.zsh \
#       Holdfast-Windows-ARM64-<version>-<build>.zip [Holdfast-Windows-x64-...zip] \
#       [--notes release-notes.html] [--upload]
#
# The zips come from Platform/Windows/scripts/New-UpdatePackage.ps1. All zips
# in one run must be the same version and build (one appcast item with one
# enclosure per architecture). Docs/AutoUpdates.md describes the whole flow.
set -euo pipefail

ROOT="${0:A:h:h}"
REPO="${HOLDFAST_UPDATE_REPO:-TOOPRICEYY/Executive_Dysfunction}"
FEED_TAG="${HOLDFAST_UPDATE_FEED_TAG:-update-feed}"
# Must equal HOLDFAST_UPDATE_FEED_URL in Platform/Windows/ui/CMakeLists.txt.
FEED_URL="${HOLDFAST_WINDOWS_FEED_URL:-https://github.com/$REPO/releases/download/$FEED_TAG/appcast-windows.xml}"
FEED_DIR="${HOLDFAST_WINDOWS_FEED_DIR:-$ROOT/build/update-feed/windows}"
DERIVED="${HOLDFAST_DERIVED_DATA:-$ROOT/build/mac-release/DerivedData}"
SPARKLE_BIN="${HOLDFAST_SPARKLE_BIN:-$DERIVED/SourcePackages/artifacts/sparkle/Sparkle/bin}"
KEY_FILE="${HOLDFAST_SPARKLE_ED_KEY_FILE:-}"

die() { print -u2 "error: $*"; exit 1; }

ZIPS=() NOTES="" UPLOAD=0
while (( $# )); do
  case "$1" in
    --upload) UPLOAD=1 ;;
    --notes) shift; NOTES="${1:-}"; [[ -f "$NOTES" ]] || die "release notes not found: $NOTES" ;;
    -*) die "unknown option: $1" ;;
    *) [[ -f "$1" ]] || die "not found: $1"; ZIPS+=("${1:A}") ;;
  esac
  shift
done
(( ${#ZIPS} )) || die "usage: ${0:t} Holdfast-Windows-<arch>-<version>-<build>.zip... [--notes file] [--upload]"
[[ "$FEED_URL" == https://* ]] || die "the feed URL must be https"
[[ -x "$SPARKLE_BIN/sign_update" ]] || die "sign_update not found in $SPARKLE_BIN (build the Mac app once, or set HOLDFAST_SPARKLE_BIN)"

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
VERSION="" BUILD="" ENCLOSURES="" SEEN_ARCH=()
for zip in "${ZIPS[@]}"; do
  name="${zip:t}"
  [[ "$name" =~ '^Holdfast-Windows-(ARM64|x64)-([0-9]+(\.[0-9]+)*)-([0-9]+)\.zip$' ]] \
    || die "unexpected package name: $name"
  arch="${match[1]}" zip_version="${match[2]}" zip_build="${match[4]}"
  (( ${SEEN_ARCH[(Ie)$arch]} == 0 )) || die "two packages for $arch"
  SEEN_ARCH+=("$arch")
  listing="$(unzip -Z1 "$zip")"
  for required in HoldfastService.exe HoldfastCtl.exe HoldfastUI.exe WinSparkle.dll version.json \
      scripts/Install.ps1 scripts/Install-Update.ps1 SharedUI/index.html; do
    [[ $'\n'"$listing"$'\n' == *$'\n'"$required"$'\n'* ]] || die "$name is missing $required"
  done
  manifest="$(unzip -p "$zip" version.json | tr -d '[:space:]')"
  [[ "$manifest" == "{\"version\":\"$zip_version\",\"build\":$zip_build}" ]] \
    || die "$name: version.json ($manifest) does not match the file name"
  # The UI must carry the same public key, or it would reject this very update.
  unzip -p "$zip" HoldfastUI.exe > "$WORK/HoldfastUI.exe"
  LC_ALL=C grep -qaF "$SPARKLE_KEY" "$WORK/HoldfastUI.exe" \
    || die "$name: HoldfastUI.exe does not embed the public key in Config/SparklePublicEDKey.txt"
  if [[ -z "$VERSION" ]]; then VERSION="$zip_version" BUILD="$zip_build"; fi
  [[ "$zip_version" == "$VERSION" && "$zip_build" == "$BUILD" ]] || die "all packages must share one version and build"
done
RELEASE_TAG="windows-$VERSION-$BUILD"
URL_PREFIX="https://github.com/$REPO/releases/download/$RELEASE_TAG"

mkdir -p "$FEED_DIR"
FEED="$FEED_DIR/appcast-windows.xml"
if [[ ! -f "$FEED" ]]; then
  code="$(curl -sSL -o "$WORK/feed.xml" -w '%{http_code}' "$FEED_URL" || true)"
  case "$code" in
    200) mv "$WORK/feed.xml" "$FEED" ;;
    404) print "No Windows feed published yet; starting a new one." ;;
    *) die "could not fetch $FEED_URL (HTTP $code); refusing to publish without the existing feed" ;;
  esac
fi
OLD_ITEMS=""
if [[ -f "$FEED" ]]; then
  latest="$(grep -oE '<sparkle:version>[0-9]+</sparkle:version>' "$FEED" | grep -oE '[0-9]+' | sort -n | tail -1 || true)"
  if [[ -n "$latest" ]] && (( BUILD <= latest )); then
    die "build $BUILD is not newer than build $latest already in the feed"
  fi
  # Everything from the first <item> to the last </item>, unchanged.
  OLD_ITEMS="$(awk '/<item>/ && !s {s=1} s {buf = buf $0 "\n"} /<\/item>/ && s {out = out buf; buf = ""} END {printf "%s", out}' "$FEED")"
fi

print "==> Signing"
for zip in "${ZIPS[@]}"; do
  arch="${${zip:t}#Holdfast-Windows-}"; arch="${arch%%-*}"
  os="windows-${(L)arch}"
  signature="$("$SPARKLE_BIN/sign_update" "${SIGNING_ARGS[@]}" -p "$zip")"
  [[ -n "$signature" ]] || die "sign_update produced no signature for ${zip:t}"
  "$SPARKLE_BIN/sign_update" "${SIGNING_ARGS[@]}" --verify "$zip" "$signature" >/dev/null \
    || die "signature for ${zip:t} does not verify"
  length="$(stat -f '%z' "$zip")"
  ENCLOSURES+="      <enclosure url=\"$URL_PREFIX/${zip:t}\" sparkle:os=\"$os\" length=\"$length\" type=\"application/zip\" sparkle:edSignature=\"$signature\"/>"$'\n'
done

DESCRIPTION=""
if [[ -n "$NOTES" ]]; then
  grep -q ']]>' "$NOTES" && die "release notes may not contain ]]>"
  DESCRIPTION="      <description><![CDATA[$(<"$NOTES")]]></description>"$'\n'
fi
PUBDATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
{
  print -r -- '<?xml version="1.0" encoding="utf-8"?>'
  print -r -- '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
  print -r -- '  <channel>'
  print -r -- '    <title>Holdfast for Windows</title>'
  print -r -- "    <link>https://github.com/$REPO/releases</link>"
  print -r -- '    <item>'
  print -r -- "      <title>Holdfast $VERSION ($BUILD)</title>"
  print -r -- "      <pubDate>$PUBDATE</pubDate>"
  print -r -- "      <sparkle:version>$BUILD</sparkle:version>"
  print -r -- "      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>"
  print -rn -- "$DESCRIPTION$ENCLOSURES"
  print -r -- '    </item>'
  [[ -n "$OLD_ITEMS" ]] && print -r -- "$OLD_ITEMS"
  print -r -- '  </channel>'
  print -r -- '</rss>'
} > "$WORK/appcast-windows.xml"
xmllint --noout "$WORK/appcast-windows.xml" 2>/dev/null || die "generated appcast is not well-formed XML"
mv "$WORK/appcast-windows.xml" "$FEED"
print "Wrote $FEED"

if (( ! UPLOAD )); then
  print "\nReady. Upload, in this order:"
  for zip in "${ZIPS[@]}"; do print "  ${zip:t}  ->  release $RELEASE_TAG of $REPO"; done
  print "  $FEED  ->  release $FEED_TAG (replacing appcast-windows.xml)"
  print "Or re-run with --upload."
  exit 0
fi

command -v gh >/dev/null || die "--upload needs the gh CLI"
if gh release view "$RELEASE_TAG" -R "$REPO" >/dev/null 2>&1; then
  gh release upload "$RELEASE_TAG" "${ZIPS[@]}" -R "$REPO" --clobber
else
  gh release create "$RELEASE_TAG" "${ZIPS[@]}" -R "$REPO" --title "Holdfast for Windows $VERSION ($BUILD)" \
    --notes "EdDSA-signed update packages. Installed copies update through WinSparkle."
fi
if ! gh release view "$FEED_TAG" -R "$REPO" >/dev/null 2>&1; then
  gh release create "$FEED_TAG" -R "$REPO" --title "Update feed" --latest=false \
    --notes "Signed Sparkle/WinSparkle appcasts. Do not delete: installed apps read their updates from here."
fi
gh release upload "$FEED_TAG" "$FEED" -R "$REPO" --clobber
print "\nPublished Holdfast for Windows $VERSION ($BUILD). Feed: $FEED_URL"
