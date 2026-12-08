#!/usr/bin/env bash
set -euo pipefail

# Build, sign, notarize, and package GraphClick as a distributable DMG.
#
# Requirements:
#   - Xcode command line tools
#   - create-dmg:           brew install create-dmg
#   - A "Developer ID Application" certificate in your login keychain
#   - A notarytool keychain profile (one-time setup below)
#
# One-time notarytool setup (stores credentials in the keychain):
#   notary-setup     # creates the ASC_NOTARY profile from the App Store Connect API key
# or by hand, with an App Store Connect API key:
#   xcrun notarytool store-credentials ASC_NOTARY \
#       --key AuthKey_XXXXXXXXXX.p8 --key-id XXXXXXXXXX --issuer <issuer-uuid>
#
# Usage:
#   ./scripts/release.sh                    # build + sign + notarize
#   SKIP_NOTARIZE=1 ./scripts/release.sh    # local test build, no notarization

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"

APP_NAME="GraphClick"
SCHEME="GraphClick"
CONFIG="Release"
BUILD_DIR="$PROJECT_DIR/build"
RELEASE_DIR="$BUILD_DIR/$CONFIG"
APP_PATH="$RELEASE_DIR/$APP_NAME.app"
DIST_DIR="$PROJECT_DIR/dist"

SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application}"
NOTARY_PROFILE="${NOTARY_PROFILE:-ASC_NOTARY}"

if [[ "${SKIP_NOTARIZE:-0}" != "1" ]]; then
    xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" > /dev/null 2>&1 || {
        echo "error: notary profile $NOTARY_PROFILE missing or rejected: run notary-setup" >&2
        exit 1
    }
fi

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PROJECT_DIR/Resources/Info.plist")
DMG_NAME="$APP_NAME-$VERSION.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"

echo "==> Building $APP_NAME $VERSION ($CONFIG)"
# Under buildlock when it is on PATH: one build per DerivedData folder, within the host's build slots.
LOCK=()
command -v buildlock > /dev/null && LOCK=(buildlock --folder "$BUILD_DIR/DerivedData" --)
${LOCK[@]+"${LOCK[@]}"} xcodebuild \
    -project "$APP_NAME.xcodeproj" \
    -scheme "$SCHEME" \
    -configuration "$CONFIG" \
    -derivedDataPath "$BUILD_DIR/DerivedData" \
    CONFIGURATION_BUILD_DIR="$RELEASE_DIR" \
    clean build

if [[ ! -d "$APP_PATH" ]]; then
    echo "error: $APP_PATH not found after build" >&2
    exit 1
fi

echo "==> Signing app with hardened runtime"
codesign --force --deep --options runtime --timestamp \
    --entitlements "$PROJECT_DIR/$APP_NAME.entitlements" \
    --sign "$SIGN_IDENTITY" "$APP_PATH"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"

mkdir -p "$DIST_DIR"
rm -f "$DMG_PATH"

echo "==> Creating DMG"
create-dmg \
    --volname "$APP_NAME $VERSION" \
    --window-size 540 360 \
    --icon-size 96 \
    --icon "$APP_NAME.app" 140 180 \
    --app-drop-link 400 180 \
    --hide-extension "$APP_NAME.app" \
    --no-internet-enable \
    "$DMG_PATH" \
    "$APP_PATH"

echo "==> Signing DMG"
codesign --force --sign "$SIGN_IDENTITY" --timestamp "$DMG_PATH"

if [[ "${SKIP_NOTARIZE:-0}" == "1" ]]; then
    echo "==> SKIP_NOTARIZE=1, skipping notarization"
    echo "Built: $DMG_PATH"
    exit 0
fi

echo "==> Submitting to notary service (this can take a few minutes)"
xcrun notarytool submit "$DMG_PATH" \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait

echo "==> Stapling ticket"
xcrun stapler staple "$DMG_PATH"
xcrun stapler validate "$DMG_PATH"
spctl --assess --type open --context context:primary-signature --verbose "$DMG_PATH" || true

SPARKLE_DIR="$PROJECT_DIR/scripts/sparkle"
# One fixed copy of these tools, when a `sparkle-tools` helper is on PATH: the keychain's "Always Allow" for the
# Sparkle signing key binds to the program's identity, and these tools are only ad-hoc signed, so every fresh copy
# would ask again. Without the helper, the vendored folder is used as is.
if command -v sparkle-tools > /dev/null; then SPARKLE_DIR="$(sparkle-tools "$SPARKLE_DIR")"; fi
GENERATE_APPCAST="$SPARKLE_DIR/generate_appcast"
DOCS_DIR="$PROJECT_DIR/docs"
RELEASE_NOTES_DIR="$DOCS_DIR/release-notes"
if [[ -x "$GENERATE_APPCAST" ]]; then
    echo "==> Generating appcast"
    mkdir -p "$DOCS_DIR"

    # generate_appcast produces one item per archive in its input directory and
    # stamps every enclosure with the single --download-url-prefix below. Each
    # GraphClick version ships in its own GitHub release (.../download/vX.Y.Z/),
    # so handing it more than this version's DMG would rewrite older items with
    # the wrong (this-release) URL and resurrect stale entries left in dist/.
    # Generate from a clean directory holding ONLY this version's artifacts;
    # prior versions keep their own correct URLs from the committed appcast.
    APPCAST_STAGE="$(mktemp -d)"
    trap 'rm -rf "$APPCAST_STAGE"' EXIT
    cp "$DMG_PATH" "$APPCAST_STAGE/"

    # generate_appcast embeds release notes from a file sharing the archive's
    # base name; stage this version's notes alongside the DMG if present.
    for ext in html md txt; do
        NOTES_SRC="$RELEASE_NOTES_DIR/$APP_NAME-$VERSION.$ext"
        if [[ -f "$NOTES_SRC" ]]; then
            cp "$NOTES_SRC" "$APPCAST_STAGE/"
            echo "    using release notes $NOTES_SRC"
        fi
    done

    "$GENERATE_APPCAST" "$APPCAST_STAGE" \
        --download-url-prefix "https://github.com/jean-bovet/GraphClick/releases/download/v$VERSION/" \
        -o "$DOCS_DIR/appcast.xml"
    echo "Appcast written to $DOCS_DIR/appcast.xml"
    echo "Commit and push docs/appcast.xml after the GitHub release is published."
else
    echo "warning: $GENERATE_APPCAST not found, skipping appcast generation" >&2
fi

echo ""
echo "Done: $DMG_PATH"
