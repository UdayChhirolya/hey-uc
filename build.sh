#!/bin/zsh
# Builds HeyUC.app with only the Xcode Command Line Tools (no Xcode project needed).
set -euo pipefail
cd "$(dirname "$0")"

APP=build/HeyUC.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 \
  -target "$(uname -m)-apple-macos26.0" \
  Sources/*.swift \
  -framework AppKit -framework SwiftUI -framework AVFoundation -framework Speech -framework EventKit -framework FoundationModels -framework Contacts -framework ScreenCaptureKit \
  -o "$APP/Contents/MacOS/HeyUC"

cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"

# Ad-hoc signature so macOS will grant microphone / accessibility permissions.
# Sign with your own "HeyUC Dev" certificate if you made one (Keychain Access → Certificate Assistant →
# Create a Certificate…, type Code Signing). Then macOS remembers permissions across rebuilds.
# Without it, ad-hoc signing: Accessibility has to be turned on again after every build.
if security find-identity -p codesigning 2>/dev/null | grep -q '"HeyUC Dev"'; then
  codesign --force --deep --sign "HeyUC Dev" "$APP" && echo "Signed with HeyUC Dev"
else
  codesign --force --deep --sign - "$APP"
fi

echo "Built $APP"
echo "Install:  cp -R $APP /Applications/ && open /Applications/HeyUC.app"
