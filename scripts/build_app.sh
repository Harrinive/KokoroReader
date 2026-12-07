#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_NAME="KokoroReader"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
BUNDLE_ID="${BUNDLE_ID:-com.harry.kokororeader}"
DEFAULT_CERT_NAME="KokoroReader Local Dev"

echo "🔨 Building $APP_NAME (release)..."
cd "$ROOT_DIR"
swift build -c release

BIN_PATH="$ROOT_DIR/.build/release/$APP_NAME"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "❌ Binary not found at $BIN_PATH"
  exit 1
fi

echo "📦 Packaging $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

ICON_PATH="$ROOT_DIR/Resources/AppIcon.icns"
if [[ -f "$ICON_PATH" ]]; then
  cp "$ICON_PATH" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
else
  echo "⚠️  App icon not found at $ICON_PATH; building without custom icon."
fi

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
</dict>
</plist>
EOF

# Prefer local self-signed certificate so macOS TCC Accessibility permissions persist across rebuilds.
SIGN_IDENTITY="${SIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -q "\"$DEFAULT_CERT_NAME\""; then
    SIGN_IDENTITY="$DEFAULT_CERT_NAME"
  elif security find-identity -p codesigning 2>/dev/null | grep -q "\"$DEFAULT_CERT_NAME\""; then
    SIGN_IDENTITY="$DEFAULT_CERT_NAME"
  else
    SIGN_IDENTITY="-"
  fi
fi

if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "⚠️  Signing with ad-hoc identity (rebuilds may require re-granting Accessibility)."
  echo "   Run ./scripts/setup_signing_cert.sh once to create \"$DEFAULT_CERT_NAME\"."
  codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$APP_BUNDLE"
else
  echo "✍️  Signing with certificate \"$SIGN_IDENTITY\" (TCC-stable across rebuilds)..."
  codesign --force --deep --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP_BUNDLE"
fi

echo "✅ Built $APP_BUNDLE"
echo "   Run with: open \"$APP_BUNDLE\""
