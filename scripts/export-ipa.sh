#!/usr/bin/env bash
# Builds R8Film and exports it as an .ipa.
#
# Usage: scripts/export-ipa.sh [-m method] [-t team-id] [-o output-dir]
#
#   -m  debugging          Development-signed, installs on devices registered to your team (default)
#       release-testing    Ad hoc distribution (paid developer account)
#       app-store-connect  For TestFlight / App Store upload (paid developer account)
#       unsigned           No signing at all, for AltStore / Sideloadly to re-sign
#   -t  Apple team ID (10 characters). Defaults to $R8FILM_TEAM, then to the team of
#       the first "Apple Development" certificate in your keychain.
#   -o  Output folder (default: build/ipa)
#
# Signed exports use automatic signing with -allowProvisioningUpdates, so Xcode must be
# signed in to the Apple account of that team (Xcode > Settings > Accounts).
set -euo pipefail

cd "$(dirname "$0")/.."

SCHEME="R8Film-xcode"
METHOD="debugging"
TEAM="${R8FILM_TEAM:-}"
OUT="build/ipa"

while getopts "m:t:o:h" opt; do
    case "$opt" in
        m) METHOD="$OPTARG" ;;
        t) TEAM="$OPTARG" ;;
        o) OUT="$OPTARG" ;;
        h) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) exit 2 ;;
    esac
done

case "$METHOD" in
    debugging|release-testing|app-store-connect|unsigned) ;;
    *) echo "error: unknown method '$METHOD' (debugging, release-testing, app-store-connect, unsigned)" >&2; exit 2 ;;
esac

BUILD="build"
ARCHIVE="$BUILD/R8Film.xcarchive"
mkdir -p "$BUILD" "$OUT"
rm -rf "$ARCHIVE"

if [[ "$METHOD" == "unsigned" ]]; then
    echo "==> Archiving (unsigned)"
    xcodebuild archive -quiet \
        -scheme "$SCHEME" -configuration Release \
        -destination "generic/platform=iOS" \
        -archivePath "$ARCHIVE" \
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""

    echo "==> Packaging"
    STAGE="$(mktemp -d)"
    trap 'rm -rf "$STAGE"' EXIT
    mkdir "$STAGE/Payload"
    cp -R "$ARCHIVE/Products/Applications/"*.app "$STAGE/Payload/"
    # Ad-hoc signature carrying the entitlements, so AltStore / Sideloadly see and keep them
    # (Hotspot Configuration, to join the camera's Wi-Fi) when they re-sign the app.
    codesign --force --sign - --entitlements R8Film.entitlements "$STAGE/Payload/"*.app
    IPA="$OUT/R8Film-unsigned.ipa"
    rm -f "$IPA"
    (cd "$STAGE" && zip -qry - Payload) > "$IPA"
else
    if [[ -z "$TEAM" ]]; then
        TEAM="$(security find-certificate -c "Apple Development" -p 2>/dev/null \
            | openssl x509 -noout -subject 2>/dev/null \
            | sed -nE 's/.*OU ?= ?([A-Z0-9]{10}).*/\1/p' | head -1)"
    fi
    if [[ -z "$TEAM" ]]; then
        echo "error: no team ID. Pass -t TEAMID or set R8FILM_TEAM." >&2
        exit 1
    fi

    echo "==> Archiving (team $TEAM)"
    xcodebuild archive -quiet \
        -scheme "$SCHEME" -configuration Release \
        -destination "generic/platform=iOS" \
        -archivePath "$ARCHIVE" \
        -allowProvisioningUpdates \
        DEVELOPMENT_TEAM="$TEAM" CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development"

    echo "==> Exporting ($METHOD)"
    PLIST="$BUILD/ExportOptions.plist"
    cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>$METHOD</string>
    <key>teamID</key><string>$TEAM</string>
    <key>signingStyle</key><string>automatic</string>
    <key>compileBitcode</key><false/>
    <key>stripSwiftSymbols</key><true/>
</dict>
</plist>
EOF
    EXPORT="$BUILD/export"
    rm -rf "$EXPORT"
    xcodebuild -exportArchive -quiet \
        -archivePath "$ARCHIVE" \
        -exportPath "$EXPORT" \
        -exportOptionsPlist "$PLIST" \
        -allowProvisioningUpdates
    IPA="$OUT/R8Film-$METHOD.ipa"
    mv -f "$EXPORT/"*.ipa "$IPA"
fi

echo "==> $IPA ($(du -h "$IPA" | cut -f1))"
