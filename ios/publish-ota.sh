#!/bin/zsh
# Archive, export, and publish a signed OTA IPA of Photo Estate to https://home.iunknown.com/install/
# Works completely headless over SSH/herdr on johns-mac-mini (or any Mac with Xcode + ios-build keychain).
set -euo pipefail
cd "$(dirname "$0")"

HOST="${OTA_HOST:-home-compute}"
SLUG="photo-estate"
TITLE="Photo Estate"
SUBTITLE="Family photo library · photos.home.iunknown.com"
BUNDLE_ID="com.jflam.photoestate"
VERSION="1.0"
TEAM_ID="${TEAM_ID:-M52ASUK669}"

n=$(( $(cat build-number 2>/dev/null || echo 0) + 1 ))
WORK="$(mktemp -d /tmp/photo-estate-ota.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

echo "Building Photo Estate Build $n for OTA..."
xcodegen --quiet
xcodebuild -project PhotoEstate.xcodeproj -scheme PhotoEstate -configuration Release \
  -destination "generic/platform=iOS" \
  -archivePath "$WORK/PhotoEstate.xcarchive" \
  CURRENT_PROJECT_VERSION="$n" \
  -allowProvisioningUpdates archive | grep -E "error:|ARCHIVE" || true

[[ -d "$WORK/PhotoEstate.xcarchive" ]] || { echo "Archive failed"; exit 1; }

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
    -archivePath "$WORK/PhotoEstate.xcarchive" \
    -exportPath "$WORK/export" \
    -exportOptionsPlist "$WORK/ExportOptions.plist" \
    -allowProvisioningUpdates >/dev/null 2>&1
}

if export_ipa "release-testing"; then
  echo "Exported Ad-Hoc IPA (release-testing)."
elif export_ipa "debugging"; then
  echo "Exported Development IPA (debugging)."
else
  echo "IPA export failed." >&2
  exit 1
fi

IPA="$WORK/export/PhotoEstate.ipa"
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

echo "Uploading Build $n to $HOST:~/estate-data/ota/$SLUG/..."
ssh -o BatchMode=yes "$HOST" "mkdir -p ~/estate-data/ota/$SLUG"
scp -q "$IPA" "${HOST}:estate-data/ota/$SLUG/$SLUG.ipa.tmp"
scp -q "$WORK/meta.json" "${HOST}:estate-data/ota/$SLUG/meta.json.tmp"
ssh -o BatchMode=yes "$HOST" "mv ~/estate-data/ota/$SLUG/$SLUG.ipa.tmp ~/estate-data/ota/$SLUG/$SLUG.ipa && mv ~/estate-data/ota/$SLUG/meta.json.tmp ~/estate-data/ota/$SLUG/meta.json"

echo "$n" > build-number
echo "Published Build $n! Open https://home.iunknown.com/install/ in Safari on your iPhone or iPad."
