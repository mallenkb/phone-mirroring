#!/usr/bin/env bash
set -euo pipefail

APP="${1:-dist/PhoneRelay.app}"

if [[ ! -d "$APP" ]]; then
  echo "error: app bundle not found: $APP" >&2
  exit 1
fi

INFO="$APP/Contents/Info.plist"
source "$(dirname "${BASH_SOURCE[0]}")/framework_paths.sh"
EXECUTABLE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$INFO")"
verify_framework_paths "$APP/Contents/MacOS/$EXECUTABLE"

ADB_HELPER="$APP/Contents/Resources/bin/adb"
SCRCPY_SERVER="$APP/Contents/Resources/scrcpy-server"
RESOURCE_BUNDLE="$APP/Contents/Resources/PhoneRelay_PhoneRelay.bundle"
HELPER_APK="$RESOURCE_BUNDLE/Contents/Resources/PhoneRelayHelper.apk"
# SwiftPM's command-line build can emit a flat bundle instead of Xcode's layout.
if [[ ! -f "$HELPER_APK" ]]; then
  HELPER_APK="$RESOURCE_BUNDLE/PhoneRelayHelper.apk"
fi
if [[ ! -f "$HELPER_APK" ]] || ! /usr/bin/unzip -tqq "$HELPER_APK"; then
  echo "error: missing or invalid PhoneRelayHelper.apk in $RESOURCE_BUNDLE" >&2
  exit 1
fi
DISPLAY_READER="$(dirname "$HELPER_APK")/DisplayGeometry.jar"
if [[ ! -f "$DISPLAY_READER" ]] || ! /usr/bin/unzip -tqq "$DISPLAY_READER" classes.dex; then
  echo "error: missing or invalid DisplayGeometry.jar in $RESOURCE_BUNDLE" >&2
  exit 1
fi
if [[ ! -f "$APP/Contents/Frameworks/Sparkle.framework/Sparkle" ]]; then
  echo "error: missing embedded Sparkle framework" >&2
  exit 1
fi

if [[ ! -x "$ADB_HELPER" ]]; then
  echo "error: release app is missing the executable adb helper: $ADB_HELPER" >&2
  exit 1
fi
if [[ ! -f "$SCRCPY_SERVER" ]]; then
  echo "error: release app is missing scrcpy-server: $SCRCPY_SERVER" >&2
  exit 1
fi
for architecture in x86_64 arm64; do
  if ! lipo -archs "$ADB_HELPER" | tr ' ' '\n' | grep -Fxq "$architecture"; then
    echo "error: bundled adb is missing the $architecture architecture" >&2
    exit 1
  fi
done
if ! /usr/bin/unzip -tqq "$SCRCPY_SERVER"; then
  echo "error: bundled scrcpy-server is not a valid jar/zip archive" >&2
  exit 1
fi

/usr/libexec/PlistBuddy -c "Print :NSLocalNetworkUsageDescription" "$INFO" >/dev/null
bonjour_services="$(/usr/libexec/PlistBuddy -c "Print :NSBonjourServices" "$INFO")"
for service in _adb._tcp _adb-tls-connect._tcp _adb-tls-pairing._tcp; do
  if ! printf '%s\n' "$bonjour_services" | grep -Fxq "    $service"; then
    echo "error: Info.plist is missing Bonjour service $service" >&2
    exit 1
  fi
done

tmpdir="$(mktemp -d)"
cleanup() {
  rm -rf "$tmpdir"
}
trap cleanup EXIT

app_entitlements="$tmpdir/app-entitlements.plist"
codesign -d --entitlements :- "$APP" >"$app_entitlements" 2>/dev/null || {
  echo "error: could not read app entitlements from $APP" >&2
  exit 1
}
plutil -lint "$app_entitlements" >/dev/null

if [[ -f "$APP/Contents/embedded.provisionprofile" ]]; then
  profile_plist="$tmpdir/embedded-profile.plist"
  security cms -D -i "$APP/Contents/embedded.provisionprofile" >"$profile_plist" 2>/dev/null || {
    echo "error: could not decode embedded provisioning profile." >&2
    exit 1
  }

  provisions_all_devices="$(/usr/libexec/PlistBuddy -c "Print :ProvisionsAllDevices" "$profile_plist" 2>/dev/null || true)"
  if [[ "$provisions_all_devices" != "true" ]]; then
    echo "error: embedded provisioning profile is not a direct-distribution profile." >&2
    exit 1
  fi

  profile_app_id="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:com.apple.application-identifier" "$profile_plist" 2>/dev/null || true)"
  signed_app_id="$(/usr/libexec/PlistBuddy -c "Print :com.apple.application-identifier" "$app_entitlements" 2>/dev/null || true)"
  if [[ -n "$profile_app_id" && -n "$signed_app_id" && "$profile_app_id" != "$signed_app_id" ]]; then
    echo "error: embedded provisioning profile does not match the signed app identifier." >&2
    exit 1
  fi
fi

# PlistBuddy uses ':' as the path separator. Dots in entitlement names are literal.
has_entitlement() {
  /usr/libexec/PlistBuddy -c "Print :$2" "$1" >/dev/null 2>&1
}

if has_entitlement "$app_entitlements" com.apple.security.app-sandbox; then
  echo "error: release app must not be sandboxed; App Sandbox breaks adb Wi-Fi handoff." >&2
  exit 1
fi

for forbidden in \
  com.apple.security.cs.allow-dyld-environment-variables \
  com.apple.security.cs.disable-library-validation; do
  if has_entitlement "$app_entitlements" "$forbidden"; then
    echo "error: release app contains forbidden hardened-runtime exception: $forbidden" >&2
    exit 1
  fi
done

helper_entitlements="$tmpdir/adb.entitlements.plist"
codesign -d --entitlements :- "$ADB_HELPER" >"$helper_entitlements"
# A signed executable without an entitlement blob produces empty output.
if [[ -s "$helper_entitlements" ]]; then
  plutil -lint "$helper_entitlements" >/dev/null
  for forbidden in com.apple.security.app-sandbox com.apple.security.inherit; do
    if has_entitlement "$helper_entitlements" "$forbidden"; then
      echo "error: release helper must not carry $forbidden: $ADB_HELPER" >&2
      exit 1
    fi
  done
fi

codesign --verify --deep --strict --verbose=2 "$APP" >/dev/null
echo "Release artifact verified: $APP"
