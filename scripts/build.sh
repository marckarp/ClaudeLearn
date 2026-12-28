#!/bin/zsh
# Builds dist/ClaudeLearn.app
set -e
cd "${0:A:h}/.."
swift build -c release --product Learn
APP=dist/ClaudeLearn.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp assets/AppIcon.icns "$APP/Contents/Resources/"
cp ThirdPartyLicenses.txt "$APP/Contents/Resources/"
cp "$(swift build -c release --show-bin-path)/Learn" "$APP/Contents/MacOS/ClaudeLearn"
# The compiler leaves this folder's path, and so your username, in the program. Blank it out, keeping the length.
HERE="$PWD" LC_ALL=C perl -pi -e 's{\Q$ENV{HERE}\E}{"/" . "x" x (length($ENV{HERE}) - 1)}ge' "$APP/Contents/MacOS/ClaudeLearn"
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>ClaudeLearn</string>
<key>CFBundleExecutable</key><string>ClaudeLearn</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIdentifier</key><string>local.learn.app</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.2</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.education</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
P
codesign --force --sign - "$APP"
echo "Built $PWD/$APP"
