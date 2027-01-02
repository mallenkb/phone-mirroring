#!/usr/bin/env bash
# Rebuild the small, standalone geometry reader with the local Android SDK.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SDK="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
export JAVA_HOME="${JAVA_HOME:-/Applications/Android Studio.app/Contents/jbr/Contents/Home}"
export PATH="$JAVA_HOME/bin:$PATH"
PLATFORM="$SDK/platforms/android-36/android.jar"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cd "$ROOT"
javac --release 11 -classpath "$PLATFORM" -d "$WORK" AndroidDisplay/DisplayGeometry.java AndroidDisplay/Preview.java
"$SDK/build-tools/36.0.0/d8" --release --min-api 28 --lib "$PLATFORM" \
    --output "$WORK/DisplayGeometry.jar" "$WORK/com/mallenkb/phonerelay/DisplayGeometry.class" "$WORK/com/mallenkb/phonerelay/Preview.class"
RESOURCE="Sources/PhoneRelay/Resources/DisplayGeometry.jar"
cp "$WORK/DisplayGeometry.jar" "$RESOURCE"
MANIFEST="scripts/release-artifacts.sha256"
grep -vF "  $RESOURCE" "$MANIFEST" > "$WORK/manifest"
shasum -a 256 "$RESOURCE" >> "$WORK/manifest"
cp "$WORK/manifest" "$MANIFEST"
