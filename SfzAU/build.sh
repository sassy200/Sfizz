#!/bin/bash
# Usage: TEAM_ID=XXXXXXXXXX ./build.sh   (needs Xcode, then: brew install cmake xcodegen)
set -euo pipefail
: "${TEAM_ID:?set TEAM_ID}"
# Pinned: the patches below are written against this sfizz commit.
[ -d sfizz ] || git clone https://github.com/sfztools/sfizz.git
git -C sfizz checkout 8f58bd979305f454989c9c783c6ec0a21fe8dc41
git -C sfizz submodule update --init --recursive
git -C sfizz apply --reverse --check ../sfizz-streaming.patch 2>/dev/null || git -C sfizz apply ../sfizz-streaming.patch
cmake -S . -B build -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=16.0 \
  -DCMAKE_BUILD_TYPE=Release
cmake --build build --target sfizz_static -j 8
libtool -static -o libsfizz_all.a $(find build -name '*.a')
xcodegen generate
xcodebuild -project SfzAU.xcodeproj -scheme SfzHost -configuration Release \
  -destination 'generic/platform=iOS' -archivePath out/SfzAU.xcarchive \
  DEVELOPMENT_TEAM="$TEAM_ID" -allowProvisioningUpdates archive
cat > out/export.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>method</key><string>debugging</string>
<key>teamID</key><string>$TEAM_ID</string>
</dict></plist>
EOF
xcodebuild -exportArchive -archivePath out/SfzAU.xcarchive -exportPath out/ipa \
  -exportOptionsPlist out/export.plist -allowProvisioningUpdates
