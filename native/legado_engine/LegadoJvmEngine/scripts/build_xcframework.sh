#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ENGINE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TOOLCHAIN_ROOT="$HOME/.local/legado-toolchain"
OPENJDK_BUILD_ROOT="$TOOLCHAIN_ROOT/src/openjdk-mobile/build"
HOST_JDK28="$OPENJDK_BUILD_ROOT/macosx-x86_64-server-release/jdk/bin"
SIM_BUILD="$OPENJDK_BUILD_ROOT/iossim-x86_64-zero-release"
DEV_BUILD="$OPENJDK_BUILD_ROOT/ios-aarch64-zero-release"
LIBFFI_ROOT="$TOOLCHAIN_ROOT/libffi-ios"

BUILD_TMP="$ENGINE_DIR/build/xcframework-stage"
DIST_DIR="$ENGINE_DIR/dist"
OUT_XCFRAMEWORK="$DIST_DIR/LegadoCoreEngine.xcframework"
JAR_PATH="$ENGINE_DIR/build/libs/legado-core-all.jar"

echo ">>> [1/4] Building legado-core-all.jar via Gradle..."
JAVA_HOME="$TOOLCHAIN_ROOT/jdk21/Contents/Home" \
  "$TOOLCHAIN_ROOT/gradle/bin/gradle" -p "$ENGINE_DIR" --no-daemon fatJar

if [ ! -f "$JAR_PATH" ]; then
  echo "ERROR: Fat JAR not found at $JAR_PATH" >&2
  exit 1
fi
ls -lh "$JAR_PATH"

echo ">>> [2/4] Packing per-arch 13-module OpenJDK 28 jimages (with jdk.localedata, clean of _the.* stamps)..."
MODS=(
  java.base
  java.logging
  java.xml
  java.naming
  java.sql
  java.prefs
  java.security.sasl
  java.transaction.xa
  jdk.crypto.ec
  jdk.charsets
  jdk.localedata
  jdk.unsupported
  jdk.net
)

build_jimage() {
  local ARCH_KEY="$1"
  local TARGET_PLATFORM="$2"
  local ARCH_OVERRIDE_BUILD="$3"
  local OUT_CACHE="$ENGINE_DIR/build/jimage-cache-$ARCH_KEY"

  # Rebuild whenever module list, OpenJDK archive, conf, cacerts, or tzdb.dat changes
  local SIG_PARTS=("${MODS[@]}")
  local SIG_SOURCE="${ARCH_OVERRIDE_BUILD:-$SIM_BUILD}/images/static-libs/lib/zero/libjvm.a"
  for asset in \
    "$SIG_SOURCE" \
    "$SIM_BUILD/jdk/lib/tzdb.dat" \
    "$SIM_BUILD/jdk/lib/security/cacerts" \
    "${ARCH_OVERRIDE_BUILD:+$ARCH_OVERRIDE_BUILD/jdk/lib/security/cacerts}" \
    "$SIM_BUILD/jdk/conf/security/java.security"; do
    if [ -n "$asset" ] && [ -f "$asset" ]; then
      SIG_PARTS+=("$(stat -f '%z-%m' "$asset" 2>/dev/null || wc -c < "$asset")")
    fi
  done
  local INPUT_SIG
  INPUT_SIG="$(printf '%s\n' "${SIG_PARTS[@]}" | shasum -a 256 | awk '{print substr($1,1,16)}')"
  local MARKER="v4-clean-arch-$ARCH_KEY-$INPUT_SIG"
  if [ -f "$OUT_CACHE/lib/modules" ] && [ -f "$OUT_CACHE/lib/tzdb.dat" ] && [ -f "$OUT_CACHE/lib/security/cacerts" ] && [ -f "$OUT_CACHE/.marker" ] && [ "$(cat "$OUT_CACHE/.marker")" = "$MARKER" ]; then
    ls -lh "$OUT_CACHE/lib/modules"
    return 0
  fi

  local STAGE_CLEAN="$ENGINE_DIR/build/jmods-clean-$ARCH_KEY"
  local STAGE_JMODS="$ENGINE_DIR/build/jmods-stage-$ARCH_KEY"
  rm -rf "$OUT_CACHE" "$STAGE_CLEAN" "$STAGE_JMODS"
  mkdir -p "$STAGE_CLEAN" "$STAGE_JMODS"

  for m in "${MODS[@]}"; do
    local BASE_DIR="$SIM_BUILD/jdk/modules/$m"
    # iOS static-libs-image only compiles modules with native libraries;
    # pure-Java modules (java.sql, java.transaction.xa, jdk.crypto.ec,
    # jdk.charsets, jdk.localedata, jdk.unsupported) are not produced.
    # Their bytecode is arch-independent, so fall back to the macOS host
    # JDK build (jdk-image) which compiles every module.
    if [ ! -d "$BASE_DIR" ]; then
      BASE_DIR="$OPENJDK_BUILD_ROOT/macosx-x86_64-server-release/jdk/modules/$m"
      echo ">>> Module $m not in iOS build, using host JDK module: $BASE_DIR"
    fi
    if [ ! -d "$BASE_DIR" ]; then
      echo "ERROR: Missing JDK module directory: $BASE_DIR" >&2
      exit 1
    fi
    local CLEAN_MOD="$STAGE_CLEAN/$m"
    mkdir -p "$CLEAN_MOD"
    # Copy base module without OpenJDK build stamp/metadata files (_the.*)
    cp -RL "$BASE_DIR/." "$CLEAN_MOD/"
    # Overlay architecture-specific classes (e.g. Architecture.class, PlatformProps.class) for device arm64
    if [ -n "$ARCH_OVERRIDE_BUILD" ] && [ -d "$ARCH_OVERRIDE_BUILD/jdk/modules/$m" ]; then
      cp -RL "$ARCH_OVERRIDE_BUILD/jdk/modules/$m/." "$CLEAN_MOD/"
    fi
    find "$CLEAN_MOD" -name '_the.*' -delete
    "$HOST_JDK28/jmod" create \
      --class-path "$CLEAN_MOD" \
      --target-platform "$TARGET_PLATFORM" \
      "$STAGE_JMODS/$m.jmod"
  done

  local MOD_LIST
  MOD_LIST="$(IFS=,; echo "${MODS[*]}")"
  "$HOST_JDK28/jlink" \
    --module-path "$STAGE_JMODS" \
    --add-modules "$MOD_LIST" \
    --compress=zip-6 \
    --no-header-files \
    --no-man-pages \
    --strip-debug \
    --output "$OUT_CACHE"

  mkdir -p "$OUT_CACHE/conf" "$OUT_CACHE/lib/security"
  if [ ! -d "$SIM_BUILD/jdk/conf" ] || [ ! -d "$SIM_BUILD/jdk/lib/security" ] || [ ! -f "$SIM_BUILD/jdk/lib/tzdb.dat" ]; then
    echo "ERROR: Missing required OpenJDK runtime assets under $SIM_BUILD/jdk" >&2
    exit 1
  fi
  cp -RL "$SIM_BUILD/jdk/conf/"* "$OUT_CACHE/conf/"
  if [ -n "$ARCH_OVERRIDE_BUILD" ] && [ -d "$ARCH_OVERRIDE_BUILD/jdk/conf" ]; then
    cp -RL "$ARCH_OVERRIDE_BUILD/jdk/conf/"* "$OUT_CACHE/conf/"
  fi
  cp -RL "$SIM_BUILD/jdk/lib/security/"* "$OUT_CACHE/lib/security/"
  if [ -n "$ARCH_OVERRIDE_BUILD" ] && [ -d "$ARCH_OVERRIDE_BUILD/jdk/lib/security" ]; then
    cp -RL "$ARCH_OVERRIDE_BUILD/jdk/lib/security/"* "$OUT_CACHE/lib/security/"
  fi
  cp -L "$SIM_BUILD/jdk/lib/tzdb.dat" "$OUT_CACHE/lib/"
  if [ -n "$ARCH_OVERRIDE_BUILD" ] && [ -f "$ARCH_OVERRIDE_BUILD/jdk/lib/jvm.cfg" ]; then
    cp -L "$ARCH_OVERRIDE_BUILD/jdk/lib/jvm.cfg" "$OUT_CACHE/lib/"
  elif [ -f "$SIM_BUILD/jdk/lib/jvm.cfg" ]; then
    cp -L "$SIM_BUILD/jdk/lib/jvm.cfg" "$OUT_CACHE/lib/"
  fi
  if [ ! -f "$OUT_CACHE/lib/modules" ] || [ ! -f "$OUT_CACHE/lib/security/cacerts" ] || [ ! -f "$OUT_CACHE/lib/tzdb.dat" ]; then
    echo "ERROR: Incomplete jimage cache at $OUT_CACHE (missing modules/cacerts/tzdb.dat)" >&2
    exit 1
  fi
  find "$OUT_CACHE" \( -name "*.dylib" -o -name "*.so" -o -name "*.a" \) -delete
  rm -rf "$OUT_CACHE/bin" "$OUT_CACHE/legal" "$STAGE_CLEAN" "$STAGE_JMODS"
  echo "$MARKER" > "$OUT_CACHE/.marker"
  ls -lh "$OUT_CACHE/lib/modules"
}

build_jimage "x86_64" "ios-x86_64" ""
build_jimage "arm64" "ios-aarch64" "$DEV_BUILD"

build_slice() {
  local SLICE_NAME="$1"
  local SDK_NAME="$2"
  local TARGET_TRIPLE="$3"
  local MOBILE_BUILD="$4"
  local LIBFFI_A="$5"
  local PLATFORM_NAME="$6"
  local JIMAGE_CACHE="$7"

  echo ">>> [3/4] Building dynamic LegadoCoreEngine.framework for $SLICE_NAME ($TARGET_TRIPLE)..."
  local SDK_PATH
  SDK_PATH="$(xcrun --sdk "$SDK_NAME" --show-sdk-path)"
  local CLANGXX
  CLANGXX="$(xcrun --sdk "$SDK_NAME" --find clang++)"
  local STATIC_LIBS="$MOBILE_BUILD/images/static-libs/lib"

  local FW_DIR="$BUILD_TMP/$SLICE_NAME/LegadoCoreEngine.framework"
  rm -rf "$FW_DIR"
  # OpenJDK Mobile iOS static builds (os_bsd.cpp) set java_home = "<framework_dir>/lib"
  # and os::set_boot_path() loads "<java_home>/lib/modules" -> "<framework_dir>/lib/lib/modules".
  mkdir -p "$FW_DIR/Headers" "$FW_DIR/Modules" "$FW_DIR/lib/lib/security" "$FW_DIR/lib/conf"

  local FORCE_LIBS=()
  for lib in \
    "$STATIC_LIBS/zero/libjvm.a" \
    "$LIBFFI_A" \
    "$STATIC_LIBS/libjava.a" \
    "$STATIC_LIBS/libjimage.a" \
    "$STATIC_LIBS/libzip.a" \
    "$STATIC_LIBS/libnet.a" \
    "$STATIC_LIBS/libnio.a" \
    "$STATIC_LIBS/libextnet.a" \
    "$STATIC_LIBS/libverify.a" \
    "$STATIC_LIBS/libprefs.a"; do
    if [ ! -f "$lib" ]; then
      echo "ERROR: Missing required OpenJDK static library for $SLICE_NAME: $lib" >&2
      exit 1
    fi
    FORCE_LIBS+=("-Wl,-force_load,$lib")
  done

  "$CLANGXX" -std=c++17 -O2 -fobjc-arc -fobjc-arc-exceptions -dynamiclib \
    -target "$TARGET_TRIPLE" \
    -isysroot "$SDK_PATH" \
    -install_name "@rpath/LegadoCoreEngine.framework/LegadoCoreEngine" \
    -I"$ENGINE_DIR/objc" \
    -I"$MOBILE_BUILD/jdk/include" \
    -I"$MOBILE_BUILD/jdk/include/ios" \
    "$ENGINE_DIR/objc/LegadoEngine.mm" \
    "${FORCE_LIBS[@]}" \
    -framework Foundation -framework CoreFoundation -framework Security \
    -lz -liconv -lc++ \
    -o "$FW_DIR/LegadoCoreEngine"

  # Public header & modulemap
  cp "$ENGINE_DIR/objc/LegadoEngine.h" "$FW_DIR/Headers/LegadoEngine.h"
  cat > "$FW_DIR/Modules/module.modulemap" <<'EOF'
framework module LegadoCoreEngine {
  umbrella header "LegadoEngine.h"
  export *
  module * { export * }
}
EOF

  # Info.plist
  cat > "$FW_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>LegadoCoreEngine</string>
  <key>CFBundleIdentifier</key>
  <string>com.leaflow.LegadoCoreEngine</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>LegadoCoreEngine</string>
  <key>CFBundlePackageType</key>
  <string>FMWK</string>
  <key>CFBundleShortVersionString</key>
  <string>2.0.0</string>
  <key>CFBundleVersion</key>
  <string>2</string>
  <key>MinimumOSVersion</key>
  <string>16.0</string>
  <key>CFBundleSupportedPlatforms</key>
  <array>
    <string>$PLATFORM_NAME</string>
  </array>
</dict>
</plist>
EOF

  # Embed OpenJDK runtime image + Legado core fat JAR inside framework bundle (<fw>/lib == java_home)
  for required_asset in "$JIMAGE_CACHE/lib/modules" "$JIMAGE_CACHE/lib/tzdb.dat" "$JIMAGE_CACHE/lib/security/cacerts"; do
    if [ ! -f "$required_asset" ]; then
      echo "ERROR: Missing required jimage asset for $SLICE_NAME: $required_asset" >&2
      exit 1
    fi
  done
  cp -L "$JIMAGE_CACHE/lib/modules" "$FW_DIR/lib/lib/modules"
  cp -L "$JIMAGE_CACHE/lib/tzdb.dat" "$FW_DIR/lib/lib/"
  if [ -f "$JIMAGE_CACHE/lib/jvm.cfg" ]; then
    cp -L "$JIMAGE_CACHE/lib/jvm.cfg" "$FW_DIR/lib/lib/"
  fi
  cp -RL "$JIMAGE_CACHE/lib/security/"* "$FW_DIR/lib/lib/security/"
  cp -RL "$JIMAGE_CACHE/conf/"* "$FW_DIR/lib/conf/"
  cp "$JAR_PATH" "$FW_DIR/lib/legado-core-all.jar"

  du -sh "$FW_DIR" "$FW_DIR/LegadoCoreEngine"
}

rm -rf "$BUILD_TMP" "$OUT_XCFRAMEWORK"
mkdir -p "$BUILD_TMP" "$DIST_DIR"

build_slice "ios-simulator" "iphonesimulator" "x86_64-apple-ios16.0-simulator" \
  "$SIM_BUILD" "$LIBFFI_ROOT/simulator-x86_64/libffi.a" "iPhoneSimulator" \
  "$ENGINE_DIR/build/jimage-cache-x86_64"

build_slice "ios-device" "iphoneos" "arm64-apple-ios16.0" \
  "$DEV_BUILD" "$LIBFFI_ROOT/device/libffi.a" "iPhoneOS" \
  "$ENGINE_DIR/build/jimage-cache-arm64"

echo ">>> [4/4] Packaging LegadoCoreEngine.xcframework..."
xcodebuild -create-xcframework \
  -framework "$BUILD_TMP/ios-simulator/LegadoCoreEngine.framework" \
  -framework "$BUILD_TMP/ios-device/LegadoCoreEngine.framework" \
  -output "$OUT_XCFRAMEWORK"

echo ">>> DONE: $OUT_XCFRAMEWORK"
du -sh "$OUT_XCFRAMEWORK"
