#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
TOOLCHAIN_ROOT="$HOME/.local/legado-toolchain"
MOBILE_BUILD="$TOOLCHAIN_ROOT/src/openjdk-mobile/build/iossim-x86_64-zero-release"
LIBFFI_SIM="$TOOLCHAIN_ROOT/libffi-ios/simulator-x86_64/libffi.a"
POC_JAR="$ROOT/OpenJdkMobile/poc/kotlin/build/libs/poc-all.jar"
OUT_DIR="$ROOT/OpenJdkMobile/poc/ios/build"

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR/lib/modules" "$OUT_DIR/conf"

echo ">>> [1/3] Staging minimal OpenJDK Mobile runtime modules beside executable..."
MODS=(java.base java.logging java.xml java.naming java.sql java.prefs jdk.crypto.ec jdk.charsets jdk.unsupported jdk.net)
for m in "${MODS[@]}"; do
  if [ -d "$MOBILE_BUILD/jdk/modules/$m" ]; then
    cp -R "$MOBILE_BUILD/jdk/modules/$m" "$OUT_DIR/lib/modules/"
  fi
done
cp -R "$MOBILE_BUILD/jdk/conf/"* "$OUT_DIR/conf/" 2>/dev/null || true
cp -R "$MOBILE_BUILD/jdk/lib/"* "$OUT_DIR/lib/" 2>/dev/null || true
# Remove any host/dylib junk from lib if present
find "$OUT_DIR/lib" -maxdepth 2 \( -name "*.dylib" -o -name "*.so" \) -delete 2>/dev/null || true
echo ">>> Staged runtime size:"
du -sh "$OUT_DIR/lib" "$OUT_DIR/conf"

echo ">>> [2/3] Compiling & linking iOS Simulator PoC binary with OpenJDK Zero static libs..."
SDK_PATH="$(xcrun --sdk iphonesimulator --show-sdk-path)"
CLANGXX="$(xcrun --sdk iphonesimulator --find clang++)"
STATIC_LIBS="$MOBILE_BUILD/images/static-libs/lib"

FORCE_LIBS=()
for lib in \
  "$STATIC_LIBS/zero/libjvm.a" \
  "$LIBFFI_SIM" \
  "$STATIC_LIBS/libjava.a" \
  "$STATIC_LIBS/libjimage.a" \
  "$STATIC_LIBS/libzip.a" \
  "$STATIC_LIBS/libnet.a" \
  "$STATIC_LIBS/libnio.a" \
  "$STATIC_LIBS/libextnet.a" \
  "$STATIC_LIBS/libverify.a" \
  "$STATIC_LIBS/libprefs.a"; do
  if [ -f "$lib" ]; then
    FORCE_LIBS+=("-Wl,-force_load,$lib")
  fi
done

"$CLANGXX" -std=c++17 -O2 -fobjc-arc \
  -target x86_64-apple-ios16.0-simulator \
  -isysroot "$SDK_PATH" \
  -I"$MOBILE_BUILD/jdk/include" \
  -I"$MOBILE_BUILD/jdk/include/ios" \
  "$ROOT/OpenJdkMobile/poc/ios/main.mm" \
  "${FORCE_LIBS[@]}" \
  -framework Foundation -framework CoreFoundation -framework Security \
  -lz -liconv -lc++ \
  -o "$OUT_DIR/poc_sim"

ls -lh "$OUT_DIR/poc_sim"

echo ">>> [3/3] Booting iOS Simulator & running OpenJDK Zero PoC..."
SIM_ID="BC636710-0BD0-4C7B-8AC1-09AEEDDDF2A5"
xcrun simctl boot "$SIM_ID" 2>/dev/null || true
xcrun simctl spawn "$SIM_ID" "$OUT_DIR/poc_sim" "$OUT_DIR" "$POC_JAR" 20
