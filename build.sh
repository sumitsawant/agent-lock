#!/bin/zsh
set -euo pipefail

script_dir=${0:A:h}
build_dir="$script_dir/build"
app_dir="$build_dir/Agent Lock.app"
contents_dir="$app_dir/Contents"
dmg_root="$build_dir/dmg-root"
version=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$script_dir/Info.plist")
dmg_path="$build_dir/Agent-Lock-$version.dmg"
iconset_dir="$build_dir/AgentAwake.iconset"
icon_master="$build_dir/AgentAwake-1024.png"

/bin/rm -rf "$app_dir"
mkdir -p "$contents_dir/MacOS" "$contents_dir/Resources"

/usr/bin/swift "$script_dir/Tools/render-icon.swift" "$icon_master"
/bin/rm -rf "$iconset_dir"
/bin/mkdir -p "$iconset_dir"
for spec in \
  "16 icon_16x16.png" \
  "32 icon_16x16@2x.png" \
  "32 icon_32x32.png" \
  "64 icon_32x32@2x.png" \
  "128 icon_128x128.png" \
  "256 icon_128x128@2x.png" \
  "256 icon_256x256.png" \
  "512 icon_256x256@2x.png" \
  "512 icon_512x512.png" \
  "1024 icon_512x512@2x.png"; do
  pixels=${spec%% *}
  filename=${spec#* }
  /usr/bin/sips -z "$pixels" "$pixels" "$icon_master" --out "$iconset_dir/$filename" >/dev/null
done
/usr/bin/iconutil -c icns "$iconset_dir" -o "$contents_dir/Resources/AgentAwake.icns"

/usr/bin/swiftc \
  -O \
  -target "$(/usr/bin/uname -m)-apple-macos13.0" \
  -framework AppKit \
  -framework IOKit \
  -framework LocalAuthentication \
  -framework ServiceManagement \
  -o "$contents_dir/MacOS/AgentAwake" \
  "$script_dir/Sources/main.swift"

/bin/cp "$script_dir/Info.plist" "$contents_dir/Info.plist"
/usr/bin/codesign --force --deep --sign - "$app_dir"

/bin/rm -rf "$dmg_root"
/bin/mkdir -p "$dmg_root"
/bin/cp -R "$app_dir" "$dmg_root/Agent Lock.app"
/bin/ln -s /Applications "$dmg_root/Applications"
/bin/rm -f "$dmg_path"
/usr/bin/hdiutil create -quiet -volname "Agent Lock" -srcfolder "$dmg_root" -ov -format UDZO "$dmg_path"

echo "$dmg_path"
