#!/usr/bin/env bash
# Build release-signed, size-checked split APKs for the IzzyOnDroid listing.
# Secrets are read from environment variables only and never written to the repo.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

FLUTTER="${FLUTTER_BIN:-$HOME/development/flutter/bin/flutter}"
ANDROID_SDK="${ANDROID_SDK_ROOT:-$HOME/android-sdk}"
APKSIGNER="$(find "$ANDROID_SDK/build-tools" -name apksigner -type f | sort | tail -1)"
AAPT="$(find "$ANDROID_SDK/build-tools" -name aapt -type f | sort | tail -1)"
MAX_BYTES=$((30 * 1024 * 1024))

: "${CT_STORE_FILE:?Set CT_STORE_FILE to the existing release keystore path}"
: "${CT_STORE_PASSWORD:?Set CT_STORE_PASSWORD}"
: "${CT_KEY_ALIAS:?Set CT_KEY_ALIAS}"
: "${CT_KEY_PASSWORD:?Set CT_KEY_PASSWORD}"

KEY_PROPS="android/key.properties"
cleanup() { rm -f "$KEY_PROPS"; }
trap cleanup EXIT

# Escape backslashes so Windows-style keystore paths also work.
esc() { printf '%s' "$1" | sed 's/\\/\\\\/g'; }
cat > "$KEY_PROPS" <<EOF
storeFile=$(esc "$CT_STORE_FILE")
keyAlias=$(esc "$CT_KEY_ALIAS")
storePassword=$(esc "$CT_STORE_PASSWORD")
keyPassword=$(esc "$CT_KEY_PASSWORD")
EOF
chmod 600 "$KEY_PROPS"

"$FLUTTER" build apk --release --split-per-abi

OUT="build/izzy-release"
rm -rf "$OUT"
mkdir -p "$OUT"
cp build/app/outputs/flutter-apk/app-armeabi-v7a-release.apk "$OUT/CloudTune-armv7.apk"
cp build/app/outputs/flutter-apk/app-arm64-v8a-release.apk "$OUT/CloudTune-arm64.apk"
cp build/app/outputs/flutter-apk/app-x86_64-release.apk "$OUT/CloudTune-x86_64.apk"

for apk in "$OUT"/*.apk; do
  size="$(stat -c%s "$apk")"
  if (( size > MAX_BYTES )); then
    echo "FAIL: $(basename "$apk") is $size bytes (IzzyOnDroid limit: $MAX_BYTES)" >&2
    exit 1
  fi
  if "$APKSIGNER" verify --print-certs "$apk" 2>/dev/null | grep -q 'CN=Android Debug'; then
    echo "FAIL: $(basename "$apk") is still debug-signed" >&2
    exit 1
  fi
  if "$AAPT" dump badging "$apk" | grep -Eq 'application-debuggable|application-testOnly'; then
    echo "FAIL: $(basename "$apk") carries debuggable/testOnly" >&2
    exit 1
  fi
  printf 'OK %-24s %8s bytes  ' "$(basename "$apk")" "$size"
  "$AAPT" dump badging "$apk" | head -1 | sed -E 's/^package: //'
done

echo
echo "Signing certificate (copy this SHA-256 into the Codeberg request):"
"$APKSIGNER" verify --print-certs "$OUT/CloudTune-arm64.apk" 2>/dev/null \
  | grep 'SHA-256 digest'
echo
echo "Assets ready in: $OUT"
