#!/bin/zsh
# Builds DropBridge.app in this folder, for both Apple silicon and Intel Macs.
# With --download it also makes DropBridge.zip to share. That copy is signed without a certificate,
# because a personal one would show its owner's email address to everyone who downloads it.
set -euo pipefail
cd "${0:h}"
app="$PWD/DropBridge.app"
work=$(mktemp -d)
stage="$work/DropBridge.app"
share="$stage/Contents/PlugIns/DropBridgeShare.appex"
mkdir -p "$stage/Contents/MacOS" "$stage/Contents/Resources" "$share/Contents/MacOS" "$share/Contents/Resources"

both=(-c release --arch arm64 --arch x86_64)
swift build $both --product DropBridge &
jobs=($!)
for arch in arm64 x86_64; do
  swiftc -O -parse-as-library -application-extension -module-name DropBridgeShare -swift-version 5 \
    -target "$arch-apple-macosx14.0" ShareExtension/ShareExtension.swift \
    -Xlinker -e -Xlinker _NSExtensionMain -o "$work/share-$arch" &
  jobs+=($!)
done
if [[ ! -f Resources/AppIcon.icns || Resources/make-icon.swift -nt Resources/AppIcon.icns ]]; then
  icons="$work/AppIcon.iconset"; mkdir -p "$icons"
  swift Resources/make-icon.swift "$icons"
  iconutil -c icns "$icons" -o Resources/AppIcon.icns
fi
for job in $jobs; do wait $job; done

cp "$(swift build $both --show-bin-path)/DropBridge" "$stage/Contents/MacOS/"
lipo -create "$work/share-arm64" "$work/share-x86_64" -output "$share/Contents/MacOS/DropBridgeShare"
cp Resources/Info.plist "$stage/Contents/"
cp ShareExtension/Info.plist "$share/Contents/"
cp Resources/AppIcon.icns "$stage/Contents/Resources/"
cp Resources/AppIcon.icns "$share/Contents/Resources/"

sign() { # sign <identity> <app>
  codesign --force --options runtime --timestamp=none --sign "$1" --entitlements ShareExtension/ShareExtension.entitlements "$2/Contents/PlugIns/DropBridgeShare.appex"
  codesign --force --options runtime --timestamp=none --sign "$1" "$2"
  codesign --verify --deep --strict "$2"
}

if [[ "${1:-}" == --download ]]; then
  mkdir "$work/download"
  copy="$work/download/DropBridge.app"
  ditto "$stage" "$copy"
  # Debug symbols hold the folder names of the Mac it was built on.
  strip -S -x "$copy/Contents/MacOS/DropBridge" "$copy/Contents/PlugIns/DropBridgeShare.appex/Contents/MacOS/DropBridgeShare"
  sign - "$copy"
  ditto -c -k --norsrc --noextattr --keepParent "$copy" "$work/DropBridge.zip"
  mv -f "$work/DropBridge.zip" DropBridge.zip
  echo "Built $PWD/DropBridge.zip"
fi

# A real signing identity lets macOS remember the permissions you grant between builds.
identity=$(security find-identity -v -p codesigning | awk '/Apple Development|Developer ID Application/{print $2; exit}')
sign "${identity:--}" "$stage"

rm -rf "$app"
mv "$stage" "$app"
echo "Built $app"
