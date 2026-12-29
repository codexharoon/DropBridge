#!/bin/zsh
# Builds DropBridge.app in this folder.
set -euo pipefail
cd "${0:h}"
arch=$(uname -m)
app="$PWD/DropBridge.app"
stage=$(mktemp -d)/DropBridge.app
mkdir -p "$stage/Contents/MacOS" "$stage/Contents/Resources" "$stage/Contents/PlugIns/DropBridgeShare.appex/Contents/MacOS"
share="$stage/Contents/PlugIns/DropBridgeShare.appex"

swift build -c release --product DropBridge &
main=$!
swiftc -O -parse-as-library -application-extension -module-name DropBridgeShare -swift-version 5 \
  -target "$arch-apple-macosx14.0" ShareExtension/ShareExtension.swift \
  -Xlinker -e -Xlinker _NSExtensionMain -o "$share/Contents/MacOS/DropBridgeShare" &
extension=$!
if [[ ! -f Resources/AppIcon.icns || Resources/make-icon.swift -nt Resources/AppIcon.icns ]]; then
  icons=$(mktemp -d)/AppIcon.iconset; mkdir -p "$icons"
  swift Resources/make-icon.swift "$icons"
  iconutil -c icns "$icons" -o Resources/AppIcon.icns
fi
wait $main; wait $extension

cp "$(swift build -c release --show-bin-path)/DropBridge" "$stage/Contents/MacOS/"
cp Resources/Info.plist "$stage/Contents/"
cp ShareExtension/Info.plist "$share/Contents/"
cp Resources/AppIcon.icns "$stage/Contents/Resources/"
mkdir -p "$share/Contents/Resources" && cp Resources/AppIcon.icns "$share/Contents/Resources/"

# A real signing identity lets macOS remember the permissions you grant between builds.
identity=$(security find-identity -v -p codesigning | awk '/Apple Development|Developer ID Application/{print $2; exit}')
[[ -n "$identity" ]] || identity="-"
codesign --force --options runtime --timestamp=none --sign "$identity" --entitlements ShareExtension/ShareExtension.entitlements "$share"
codesign --force --options runtime --timestamp=none --sign "$identity" "$stage"
codesign --verify --deep --strict "$stage"

rm -rf "$app"
mv "$stage" "$app"
echo "Built $app"
