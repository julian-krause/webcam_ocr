#!/bin/sh
# ./build.sh baut build/Webcam-Scanner.app, ./build.sh test prüft zusätzlich Erkennung und PDF.
set -e
cd "$(dirname "$0")"
app="build/Webcam-Scanner.app/Contents"
mkdir -p "$app/MacOS"
cp Info.plist "$app/Info.plist"
ocria="$HOME/Library/Application Support/Webcam-Scanner/ocria"
if [ ! -f "$ocria/models/ocria-nano/runtime/libonnxruntime.dylib" ]; then # Texterkennung OCRia-nano-1.5, einmalig etwa 130 MB
  uv venv -q --clear --python 3.12 "$ocria/venv"
  uv pip install -q --python "$ocria/venv/bin/python" liteparse==2.26.0
  LITEPARSE_MODEL_DIR="$ocria/models" "$ocria/venv/bin/python" "$ocria/venv/bin/lit" models pull ocria-nano
fi
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macosx14.0 *.swift -o "$app/MacOS/Scanner"
codesign --force --sign - "build/Webcam-Scanner.app"
if [ "$1" = test ]; then "$app/MacOS/Scanner" --selftest "$2"; fi
