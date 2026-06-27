#!/usr/bin/env bash
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
version="${OPENWORDS_VERSION:-0.1.0}"
build_dir="$repo_dir/.build/release"
work_dir="${OPENWORDS_PACKAGE_WORKDIR:-$(mktemp -d /private/tmp/openwords-package.XXXXXX)}"
package_dir="$work_dir/package"
staging_dir="$work_dir/dmg-staging"
app_dir="$package_dir/OpenWords.app"
dmg_path="$repo_dir/dist/OpenWords-$version-arm64.dmg"
icon_svg="$repo_dir/assets/OpenWordsIcon.svg"
iconset_dir="$package_dir/OpenWords.iconset"
sign_identity="${OPENWORDS_CODESIGN_IDENTITY:-}"

cleanup_work_dir() {
  if [[ -z "${OPENWORDS_PACKAGE_WORKDIR:-}" ]]; then
    rm -rf "$work_dir"
  fi
}
trap cleanup_work_dir EXIT

cd "$repo_dir"

if [[ -z "$sign_identity" ]]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -Fq '"OpenWords Local Code Signing"'; then
    sign_identity="OpenWords Local Code Signing"
  else
    sign_identity="-"
  fi
fi

swift build -c release --product openwords
swift build -c release --product OpenWordsDesktop

rm -rf "$package_dir" "$staging_dir"
mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Resources" "$staging_dir"

cp "$build_dir/OpenWordsDesktop" "$app_dir/Contents/MacOS/OpenWords"
chmod +x "$app_dir/Contents/MacOS/OpenWords"

if [[ -f "$icon_svg" ]] && command -v rsvg-convert >/dev/null 2>&1 && command -v iconutil >/dev/null 2>&1; then
  mkdir -p "$iconset_dir"
  rsvg-convert -w 16 -h 16 "$icon_svg" -o "$iconset_dir/icon_16x16.png"
  rsvg-convert -w 32 -h 32 "$icon_svg" -o "$iconset_dir/icon_16x16@2x.png"
  rsvg-convert -w 32 -h 32 "$icon_svg" -o "$iconset_dir/icon_32x32.png"
  rsvg-convert -w 64 -h 64 "$icon_svg" -o "$iconset_dir/icon_32x32@2x.png"
  rsvg-convert -w 128 -h 128 "$icon_svg" -o "$iconset_dir/icon_128x128.png"
  rsvg-convert -w 256 -h 256 "$icon_svg" -o "$iconset_dir/icon_128x128@2x.png"
  rsvg-convert -w 256 -h 256 "$icon_svg" -o "$iconset_dir/icon_256x256.png"
  rsvg-convert -w 512 -h 512 "$icon_svg" -o "$iconset_dir/icon_256x256@2x.png"
  rsvg-convert -w 512 -h 512 "$icon_svg" -o "$iconset_dir/icon_512x512.png"
  rsvg-convert -w 1024 -h 1024 "$icon_svg" -o "$iconset_dir/icon_512x512@2x.png"
  iconutil -c icns "$iconset_dir" -o "$app_dir/Contents/Resources/OpenWords.icns"
fi

cat > "$app_dir/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>OpenWords</string>
  <key>CFBundleIdentifier</key>
  <string>app.openwords.OpenWords</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>OpenWords</string>
  <key>CFBundleDisplayName</key>
  <string>OpenWords</string>
  <key>CFBundleIconFile</key>
  <string>OpenWords</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$version</string>
  <key>CFBundleVersion</key>
  <string>$version</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.productivity</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>OpenWords records your voice while you hold Fn so it can transcribe locally on your Mac.</string>
</dict>
</plist>
EOF

if command -v xattr >/dev/null 2>&1; then
  xattr -cr "$app_dir"
  xattr -d com.apple.FinderInfo "$app_dir" >/dev/null 2>&1 || true
  xattr -d 'com.apple.fileprovider.fpfs#P' "$app_dir" >/dev/null 2>&1 || true
fi

if command -v codesign >/dev/null 2>&1; then
  codesign --force --deep --sign "$sign_identity" "$app_dir"
  if command -v xattr >/dev/null 2>&1; then
    xattr -d com.apple.FinderInfo "$app_dir" >/dev/null 2>&1 || true
    xattr -d 'com.apple.fileprovider.fpfs#P' "$app_dir" >/dev/null 2>&1 || true
  fi
  codesign --force --deep --sign "$sign_identity" "$app_dir"
fi

ditto --norsrc --noextattr "$app_dir" "$staging_dir/OpenWords.app"
if command -v xattr >/dev/null 2>&1; then
  xattr -cr "$staging_dir/OpenWords.app"
  xattr -d com.apple.FinderInfo "$staging_dir/OpenWords.app" >/dev/null 2>&1 || true
  xattr -d 'com.apple.fileprovider.fpfs#P' "$staging_dir/OpenWords.app" >/dev/null 2>&1 || true
fi
if command -v codesign >/dev/null 2>&1; then
  codesign --force --deep --sign "$sign_identity" "$staging_dir/OpenWords.app"
fi
ln -s /Applications "$staging_dir/Applications"

mkdir -p "$repo_dir/dist"
rm -f "$dmg_path"
hdiutil create \
  -volname "OpenWords" \
  -srcfolder "$staging_dir" \
  -ov \
  -format UDZO \
  "$dmg_path"

echo "Created $dmg_path"
