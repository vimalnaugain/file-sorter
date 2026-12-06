#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app="${1:-$PWD/build/File Sorter.app}"
version="${FILE_SORTER_VERSION:-1.2.0}"
build_number="${FILE_SORTER_BUILD_NUMBER:-3}"
identity="${FILE_SORTER_SIGN_IDENTITY:--}"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$build_number" =~ ^[0-9]+$ ]]; then
    echo "Use a numeric version such as 1.2.0 and an integer build number." >&2
    exit 1
fi
mkdir -p "$app/Contents/MacOS"
mkdir -p "$app/Contents/Resources"
cp FileSorter.icns "$app/Contents/Resources/FileSorter.icns"
xcrun swiftc -swift-version 5 -module-cache-path "$PWD/module-cache" -O \
    -target "$(uname -m)-apple-macos14" FileSorter.swift GitHubUpdater.swift -o "$app/Contents/MacOS/FileSorter"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleDisplayName</key><string>File Sorter</string>
    <key>CFBundleExecutable</key><string>FileSorter</string>
    <key>CFBundleIconFile</key><string>FileSorter.icns</string>
    <key>CFBundleIdentifier</key><string>local.vimal.file-sorter</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>File Sorter</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.2.0</string>
    <key>CFBundleVersion</key><string>3</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>NSDownloadsFolderUsageDescription</key><string>File Sorter moves matching files from your Downloads folder when you click Run.</string>
    <key>NSDocumentsFolderUsageDescription</key><string>File Sorter moves files to or from the Documents folder when you choose it in a rule.</string>
    <key>NSDesktopFolderUsageDescription</key><string>File Sorter moves files to or from the Desktop folder when you choose it in a rule.</string>
</dict>
</plist>
PLIST
plutil -replace CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$build_number" "$app/Contents/Info.plist"
if [[ -n "${FILE_SORTER_GITHUB_REPOSITORY:-}" ]]; then
    plutil -insert FileSorterRepository -string "$FILE_SORTER_GITHUB_REPOSITORY" "$app/Contents/Info.plist"
fi
plutil -lint "$app/Contents/Info.plist"
signing_flags=(--force)
if [[ "$identity" != "-" ]]; then
    signing_flags+=(--options runtime --timestamp)
fi
codesign "${signing_flags[@]}" --sign "$identity" "$app"
codesign --verify --strict "$app"
"$app/Contents/MacOS/FileSorter" --self-test
