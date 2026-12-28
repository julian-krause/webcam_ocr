#!/bin/sh
# ./build.sh baut build/Webcam-Scanner.app, ./build.sh test prüft zusätzlich Erkennung und PDF.
set -e
cd "$(dirname "$0")"
app="build/Webcam-Scanner.app/Contents"
mkdir -p "$app/MacOS"
cp Info.plist "$app/Info.plist"
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macosx14.0 Scanner.swift -o "$app/MacOS/Scanner"
codesign --force --sign - "build/Webcam-Scanner.app"
if [ "$1" = test ]; then "$app/MacOS/Scanner" --selftest "$2"; fi
