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
# enclosure per architecture). Each is published as a signed .hfupdate file.
# Running again for an already-prepared build with identical zips resumes
# (e.g. --upload after a dry run, or after a failed upload); a different zip
# under an existing build number, or an older build, is refused.
#
# Updates are hosted on GitHub Releases of the public source repository,
# because WinSparkle sends no credentials. HOLDFAST_UPDATE_REPO names it
# (default TOOPRICEYY/Executive_Dysfunction). No release is marked "latest",
# and creating releases (and their tags) does not match the CI workflow's
# triggers (pushes to main, pull requests). --upload needs the gh CLI,
# signed in with write access to it. HoldfastUI.exe must embed this
# repository's feed URL, or the script refuses to publish.
# Docs/AutoUpdates.md describes the whole flow.
set -euo pipefail

ROOT="${0:A:h:h}"
REPO="${HOLDFAST_UPDATE_REPO:-TOOPRICEYY/Executive_Dysfunction}"
FEED_TAG="${HOLDFAST_UPDATE_FEED_TAG:-update-feed}"
# Must equal HOLDFAST_UPDATE_FEED_URL in Platform/Windows/ui/CMakeLists.txt;
# checked below against the URL compiled into HoldfastUI.exe.
FEED_URL="https://github.com/$REPO/releases/download/$FEED_TAG/appcast-windows.xml"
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
  for required in HoldfastService.exe HoldfastCtl.exe HoldfastUI.exe HoldfastUpdateVerify.exe WinSparkle.dll version.json \
      scripts/Install.ps1 scripts/Install-Update.ps1 SharedUI/index.html; do
    [[ $'\n'"$listing"$'\n' == *$'\n'"$required"$'\n'* ]] || die "$name is missing $required"
  done
  manifest="$(unzip -p "$zip" version.json | tr -d '[:space:]')"
  [[ "$manifest" == "{\"version\":\"$zip_version\",\"build\":$zip_build}" ]] \
    || die "$name: version.json ($manifest) does not match the file name"
  # The UI and the verifier must carry the same public key, or the installed
  # copy would reject this very update.
  for exe in HoldfastUI.exe HoldfastUpdateVerify.exe; do
    unzip -p "$zip" "$exe" > "$WORK/$exe"
    LC_ALL=C grep -qaF "$SPARKLE_KEY" "$WORK/$exe" \
      || die "$name: $exe does not embed the public key in Config/SparklePublicEDKey.txt"
  done
  # The UI must read the feed this run publishes, or installed copies would
  # never see this update (or the next).
  LC_ALL=C grep -qaF "$FEED_URL" "$WORK/HoldfastUI.exe" \
    || die "$name: HoldfastUI.exe does not read $FEED_URL; set HOLDFAST_UPDATE_REPO to match, or fix HOLDFAST_UPDATE_FEED_URL and rebuild"
  if [[ -z "$VERSION" ]]; then VERSION="$zip_version" BUILD="$zip_build"; fi
  [[ "$zip_version" == "$VERSION" && "$zip_build" == "$BUILD" ]] || die "all packages must share one version and build"
done
RELEASE_TAG="windows-$VERSION-$BUILD"
URL_PREFIX="https://github.com/$REPO/releases/download/$RELEASE_TAG"

mkdir -p "$FEED_DIR"
FEED="$FEED_DIR/appcast-windows.xml"
OUT_DIR="$FEED_DIR/$RELEASE_TAG"
mkdir -p "$WORK/out"

# Each package zip becomes a .hfupdate file: zip || ed25519 signature over the
# zip (64 bytes) || "HFUPDATE-ED25519". The elevated Install-Update.ps1 checks
# that inner signature with the installed HoldfastUpdateVerify.exe before it
# extracts anything. WinSparkle checks its own signature over the whole file.
# Ed25519 is deterministic, so the same zip always yields the same bytes here.
print "==> Signing"
UPDATES=()
for zip in "${ZIPS[@]}"; do
  arch="${${zip:t}#Holdfast-Windows-}"; arch="${arch%%-*}"
  os="windows-${(L)arch}"
  inner="$("$SPARKLE_BIN/sign_update" "${SIGNING_ARGS[@]}" -p "$zip")"
  [[ -n "$inner" ]] || die "sign_update produced no signature for ${zip:t}"
  "$SPARKLE_BIN/sign_update" "${SIGNING_ARGS[@]}" --verify "$zip" "$inner" >/dev/null \
    || die "package signature for ${zip:t} does not verify"
  print -rn -- "$inner" | base64 --decode > "$WORK/inner.sig"
  [[ "$(wc -c < "$WORK/inner.sig" | tr -d ' ')" == 64 ]] || die "unexpected signature size for ${zip:t}"
  update="$WORK/out/${zip:t:r}.hfupdate"
  { cat "$zip" "$WORK/inner.sig"; print -rn -- 'HFUPDATE-ED25519'; } > "$update"
  (( $(stat -f '%z' "$update") == $(stat -f '%z' "$zip") + 80 )) || die "could not assemble ${update:t}"
  UPDATES+=("$update")
  signature="$("$SPARKLE_BIN/sign_update" "${SIGNING_ARGS[@]}" -p "$update")"
  [[ -n "$signature" ]] || die "sign_update produced no signature for ${update:t}"
  "$SPARKLE_BIN/sign_update" "${SIGNING_ARGS[@]}" --verify "$update" "$signature" >/dev/null \
    || die "signature for ${update:t} does not verify"
  length="$(stat -f '%z' "$update")"
  ENCLOSURES+="      <enclosure url=\"$URL_PREFIX/${update:t}\" sparkle:os=\"$os\" length=\"$length\" type=\"application/octet-stream\" sparkle:edSignature=\"$signature\"/>"$'\n'
done

if [[ ! -f "$FEED" ]]; then
  code="$(curl -sSL -o "$WORK/feed.xml" -w '%{http_code}' "$FEED_URL" || true)"
  case "$code" in
    200) mv "$WORK/feed.xml" "$FEED" ;;
    404) print "No Windows feed published yet; starting a new one." ;;
    *) die "could not fetch $FEED_URL (HTTP $code); refusing to publish without the existing feed" ;;
  esac
fi
RESUME=0 OLD_ITEMS=""
if [[ -f "$FEED" ]]; then
  latest="$(grep -oE '<sparkle:version>[0-9]+</sparkle:version>' "$FEED" | grep -oE '[0-9]+' | sort -n | tail -1 || true)"
  if [[ -n "$latest" ]] && (( BUILD < latest )); then
    die "build $BUILD is older than build $latest already in the feed"
  elif [[ -n "$latest" ]] && (( BUILD == latest )); then
    # Resume only if the feed already lists exactly these bytes: same version,
    # and every enclosure identical (URL, length and signature over the file).
    item="$(awk -v b="<sparkle:version>$BUILD</sparkle:version>" \
      '/<item>/ {buf = ""; s = 1} s {buf = buf $0 "\n"} /<\/item>/ {if (s && index(buf, b)) printf "%s", buf; s = 0}' "$FEED")"
    [[ "$item" == *"<sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>"* ]] \
      || die "build $BUILD is already in the feed with a different version"
    [[ "$(print -r -- "$item" | grep -c '<enclosure ' || true)" == "${#UPDATES}" ]] \
      || die "build $BUILD is already in the feed with a different set of packages"
    for line in "${(@f)ENCLOSURES}"; do
      [[ -z "$line" || "$item" == *"${line#"      "}"* ]] \
        || die "build $BUILD is already in the feed with different package bytes"
    done
    RESUME=1
    print "Build $BUILD is already in the feed with identical packages; resuming."
  else
    # Everything from the first <item> to the last </item>, unchanged.
    OLD_ITEMS="$(awk '/<item>/ && !s {s=1} s {buf = buf $0 "\n"} /<\/item>/ && s {out = out buf; buf = ""} END {printf "%s", out}' "$FEED")"
  fi
fi

# Only now, with the feed checks passed, replace the prepared files.
mkdir -p "$OUT_DIR"
for i in {1..${#UPDATES}}; do
  mv -f "${UPDATES[$i]}" "$OUT_DIR/"
  UPDATES[$i]="$OUT_DIR/${UPDATES[$i]:t}"
done

if (( ! RESUME )); then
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
fi

if (( ! UPLOAD )); then
  print "\nReady. Upload, in this order:"
  for update in "${UPDATES[@]}"; do print "  $update  ->  release $RELEASE_TAG of $REPO"; done
  print "  $FEED  ->  release $FEED_TAG (replacing appcast-windows.xml)"
  print "Or re-run with --upload (safe to repeat for the same packages)."
  exit 0
fi

command -v gh >/dev/null || die "--upload needs the gh CLI"
if gh release view "$RELEASE_TAG" -R "$REPO" >/dev/null 2>&1; then
  gh release upload "$RELEASE_TAG" "${UPDATES[@]}" -R "$REPO" --clobber
else
  gh release create "$RELEASE_TAG" "${UPDATES[@]}" -R "$REPO" --title "Holdfast for Windows $VERSION ($BUILD)" --latest=false \
    --notes "EdDSA-signed update packages. Installed copies update through WinSparkle."
fi
if ! gh release view "$FEED_TAG" -R "$REPO" >/dev/null 2>&1; then
  gh release create "$FEED_TAG" -R "$REPO" --title "Update feed" --latest=false \
    --notes "Signed Sparkle/WinSparkle appcasts. Do not delete: installed apps read their updates from here."
fi
gh release upload "$FEED_TAG" "$FEED" -R "$REPO" --clobber
print "\nPublished Holdfast for Windows $VERSION ($BUILD). Feed: $FEED_URL"
