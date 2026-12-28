#!/usr/bin/env bash
set -euo pipefail

app="${1:?expected an Xcode.app path}"
requirement='identifier "com.apple.dt.Xcode" and (anchor apple or (anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.9] exists))'

echo "Verifying the Xcode signature and nested code in $app..."
# The outer bundle must be Apple's Xcode (direct download or Mac App Store).
# Nested components have their own identifiers and signing requirements.
/usr/bin/codesign --verify --strict -R="$requirement" "$app"
/usr/bin/codesign --verify --deep --strict "$app"
/usr/bin/codesign --verify --strict -R='anchor apple' "$app/Contents/Developer/usr/bin/xcodebuild"
