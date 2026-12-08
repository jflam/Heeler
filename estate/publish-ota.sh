#!/bin/zsh
# Archive, export, and publish a signed OTA IPA of Heeler (Estate fork) to https://home.iunknown.com/install/
# Works headless over SSH/herdr on johns-mac-mini (or any Mac with Xcode + ios-build keychain).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

HOST="${OTA_HOST:-home-compute}"
SLUG="heeler"
TITLE="Heeler"
SUBTITLE="Coding agent console & libghostty terminal · herdr-core / tmux"
BUNDLE_ID="com.jflam.heeler"
TEAM_ID="${TEAM_ID:-M52ASUK669}"
VERSION="$(sed -n 's/^[[:space:]]*MARKETING_VERSION:[[:space:]]*"\([^"]*\)".*/\1/p' project.yml | head -n 1)"
VERSION="${VERSION:-0.1.18}"

BUILD_FILE="$SCRIPT_DIR/build-number"
n=$(( $(cat "$BUILD_FILE" 2>/dev/null || echo 0) + 1 ))
REV="$(git rev-parse --short HEAD 2>/dev/null || true)"
WORK="$(mktemp -d /tmp/heeler-ota.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

echo "Building Heeler v$VERSION (Build $n, rev ${REV:-unknown}) for OTA..."
xcodegen generate --quiet

xcodebuild -project Heeler.xcodeproj -scheme Heeler -configuration Release \
  -destination "generic/platform=iOS" \
  -archivePath "$WORK/Heeler.xcarchive" \
  CURRENT_PROJECT_VERSION="$n" \
  HEELER_SOURCE_REVISION="$REV" \
  -allowProvisioningUpdates archive > "$WORK/archive.log" 2>&1 || {
    echo "Archive failed. Tail of log:" >&2
    tail -n 60 "$WORK/archive.log" >&2
    exit 1
  }

[[ -d "$WORK/Heeler.xcarchive" ]] || { echo "Archive missing"; exit 1; }
echo "Archive succeeded."

export_ipa() {
  local method="$1"
  cat > "$WORK/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>$method</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>teamID</key>
  <string>$TEAM_ID</string>
</dict>
</plist>
EOF
  rm -rf "$WORK/export"
  xcodebuild -exportArchive \
    -archivePath "$WORK/Heeler.xcarchive" \
    -exportPath "$WORK/export" \
    -exportOptionsPlist "$WORK/ExportOptions.plist" \
    -allowProvisioningUpdates > "$WORK/export-$method.log" 2>&1
}

if export_ipa "release-testing"; then
  echo "Exported Ad-Hoc IPA (release-testing)."
elif export_ipa "debugging"; then
  echo "Exported Development IPA (debugging)."
else
  echo "IPA export failed. release-testing log:" >&2
  tail -n 40 "$WORK/export-release-testing.log" >&2 || true
  echo "debugging log:" >&2
  tail -n 40 "$WORK/export-debugging.log" >&2 || true
  exit 1
fi

IPA="$WORK/export/Heeler.ipa"
[[ -f "$IPA" ]] || { echo "Missing exported IPA"; exit 1; }

PUBLISHED_AT="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
cat > "$WORK/meta.json" <<EOF
{
  "slug": "$SLUG",
  "title": "$TITLE",
  "subtitle": "$SUBTITLE",
  "bundleId": "$BUNDLE_ID",
  "version": "$VERSION",
  "build": "$n",
  "publishedAt": "$PUBLISHED_AT"
}
EOF

echo "Uploading Build $n to ${HOST}:~/estate-data/ota/$SLUG/..."
ssh -o BatchMode=yes "$HOST" "mkdir -p ~/estate-data/ota/$SLUG"
scp -q "$IPA" "${HOST}:estate-data/ota/$SLUG/$SLUG.ipa.tmp"
scp -q "$WORK/meta.json" "${HOST}:estate-data/ota/$SLUG/meta.json.tmp"
ssh -o BatchMode=yes "$HOST" "mv ~/estate-data/ota/$SLUG/$SLUG.ipa.tmp ~/estate-data/ota/$SLUG/$SLUG.ipa && mv ~/estate-data/ota/$SLUG/meta.json.tmp ~/estate-data/ota/$SLUG/meta.json"

echo "$n" > "$BUILD_FILE"
echo "Published Heeler v$VERSION Build $n! Open https://home.iunknown.com/install/ in Safari on your iPhone or iPad."
