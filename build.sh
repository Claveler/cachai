#!/bin/zsh
# Builds Cachai.app and installs it in ~/Applications.
set -e
cd "$(dirname "$0")"
swift build -c release
APP=build/Cachai.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/Cachai "$APP/Contents/MacOS/Cachai"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# Build number = commits so far, so every installed build is distinguishable in About.
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(git rev-list --count HEAD)" "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources" && cp Resources/Cachai.icns Resources/clavel.svg Resources/clavel-chrome.png Resources/fonts/ZenDots-Regular.ttf Resources/fonts/ZenDots-OFL.txt "$APP/Contents/Resources/"
# Ad-hoc signature with a fixed designated requirement, so macOS keeps the
# microphone / accessibility / screen permissions across rebuilds.
codesign --force --sign - --identifier local.cachai.app \
  -r='designated => identifier "local.cachai.app"' "$APP"
mkdir -p ~/Applications
pkill -x Cachai 2>/dev/null || true
rm -rf ~/Applications/Cachai.app ~/Applications/Dictate.app   # Dictate was the old name
cp -R "$APP" ~/Applications/
echo "Installed ~/Applications/Cachai.app"
