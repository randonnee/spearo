#!/bin/bash
set -e

APP_NAME="Spearo"
APP_BUNDLE="$APP_NAME.app"
RESOURCE_BUNDLE="${APP_NAME}_${APP_NAME}.bundle"

# Ad-hoc signing by default. An ad-hoc signature changes on every build, so macOS forgets the
# Accessibility approval each time. Set SPEARO_SIGN_IDENTITY to a signing certificate (see
# `security find-identity -v -p codesigning`) to keep the approval across rebuilds.
SIGN_IDENTITY="${SPEARO_SIGN_IDENTITY:--}"

echo "Building $APP_NAME in release mode..."
swift build -c release
BUILD_DIR="$(swift build -c release --show-bin-path)"

echo "Creating app bundle..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

# Copy binary
cp "$BUILD_DIR/$APP_NAME" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

# Copy Info.plist
cp "Sources/Spearo/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

# Copy app icon
cp "Sources/Spearo/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

# Bundle.module requires the SwiftPM resource bundle at runtime.
cp -R "$BUILD_DIR/$RESOURCE_BUNDLE" "$APP_BUNDLE/Contents/Resources/$RESOURCE_BUNDLE"

if [ "$SIGN_IDENTITY" = "-" ]; then
    echo "Signing app bundle ad-hoc for local use..."
    codesign --force --sign - "$APP_BUNDLE"
else
    echo "Signing app bundle with \"$SIGN_IDENTITY\"..."
    # Resolve the identity (name or SHA-1) to its certificate hash.
    CERT_HASH=$(security find-identity -v -p codesigning | awk -v id="$SIGN_IDENTITY" '
        { name = $0; sub(/^[^"]*"/, "", name); sub(/"[^"]*$/, "", name) }
        $2 == id || name == id { print $2; exit }')
    if [ -z "$CERT_HASH" ]; then
        echo "error: no valid code signing identity matches \"$SIGN_IDENTITY\"" >&2
        exit 1
    fi
    BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP_BUNDLE/Contents/Info.plist")
    # Pin the designated requirement to the bundle ID and certificate. codesign's default
    # requirement depends on keychain trust settings and may not hold when macOS checks it.
    codesign --force --timestamp=none --sign "$CERT_HASH" \
        --requirements "=designated => identifier \"$BUNDLE_ID\" and certificate leaf = H\"$CERT_HASH\"" \
        "$APP_BUNDLE"
fi
codesign --verify --deep --strict "$APP_BUNDLE"

echo "Build complete: $APP_BUNDLE"
echo ""
echo "To install:"
echo "  cp -r $APP_BUNDLE /Applications/"
echo ""
echo "To run:"
echo "  open $APP_BUNDLE"
echo ""
echo "IMPORTANT: Grant Accessibility permissions in:"
echo "  System Settings > Privacy & Security > Accessibility"
