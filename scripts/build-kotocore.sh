#!/usr/bin/env bash
# Builds KotoCore native libraries from source (https://github.com/jt-wang/kotocore)
# and installs them into the locations expected by KotoTalk.
#
# Usage:
#   ./scripts/build-kotocore.sh --macos
#   ./scripts/build-kotocore.sh --android
#   ./scripts/build-kotocore.sh --ios
#   ./scripts/build-kotocore.sh --all
#
# Set KOTOCORE_DIR to reuse an existing local checkout of jt-wang/kotocore.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KOTOCORE_REPO_URL="${KOTOCORE_REPO_URL:-https://github.com/jt-wang/kotocore.git}"
KOTOCORE_REF="${KOTOCORE_REF:-main}"
KOTOCORE_DIR="${KOTOCORE_DIR:-$ROOT/build/kotocore-src}"

TARGET="${1:---macos}"

ensure_src() {
  if [[ ! -f "$KOTOCORE_DIR/go.mod" ]]; then
    echo "==> Cloning $KOTOCORE_REPO_URL ($KOTOCORE_REF) into $KOTOCORE_DIR"
    mkdir -p "$(dirname "$KOTOCORE_DIR")"
    git clone --depth 1 --branch "$KOTOCORE_REF" "$KOTOCORE_REPO_URL" "$KOTOCORE_DIR"
  fi
}

build_macos() {
  ensure_src
  echo "==> Building libkotocore.dylib (macOS)"
  (cd "$KOTOCORE_DIR" && ./scripts/build-go-native.sh)
  mkdir -p "$ROOT/build/kotocore"
  cp "$KOTOCORE_DIR/build/native/macos/libkotocore.dylib" "$ROOT/build/kotocore/libkotocore.dylib"
  echo "Installed $ROOT/build/kotocore/libkotocore.dylib"
}

build_android() {
  ensure_src
  echo "==> Building libkotocore.so (Android ABIs)"
  (cd "$KOTOCORE_DIR" && ./scripts/build-go-all.sh android)
  for abi in arm64-v8a armeabi-v7a x86_64; do
    local src="$KOTOCORE_DIR/build/native/android/$abi/libkotocore.so"
    if [[ -f "$src" ]]; then
      mkdir -p "$ROOT/android/app/src/main/jniLibs/$abi"
      cp "$src" "$ROOT/android/app/src/main/jniLibs/$abi/libkotocore.so"
      echo "Installed $ROOT/android/app/src/main/jniLibs/$abi/libkotocore.so"
    fi
  done
}

build_ios() {
  ensure_src
  echo "==> Building libkotocore.a (iOS device + simulator)"
  (cd "$KOTOCORE_DIR" && ./scripts/build-go-all.sh ios)
  for sdk in iphoneos iphonesimulator; do
    local src="$KOTOCORE_DIR/build/native/ios/$sdk/libkotocore.a"
    if [[ -f "$src" ]]; then
      mkdir -p "$ROOT/ios/Runner/Frameworks/$sdk"
      cp "$src" "$ROOT/ios/Runner/Frameworks/$sdk/libkotocore.a"
      echo "Installed $ROOT/ios/Runner/Frameworks/$sdk/libkotocore.a"
    fi
  done
}

case "$TARGET" in
  --macos) build_macos ;;
  --android) build_android ;;
  --ios) build_ios ;;
  --all) build_macos; build_android; build_ios ;;
  *) echo "Usage: $0 [--macos|--android|--ios|--all]" >&2; exit 2 ;;
esac
