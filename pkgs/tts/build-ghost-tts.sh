#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
OUTPUT_DIR="${1:-"$SCRIPT_DIR/dist"}"
TARGET_OS="${GOOS:-android}"
TARGET_ARCH="${GOARCH:-arm64}"
BINARY_NAME="tts"
if [[ "$TARGET_OS" == "windows" ]]; then
  BINARY_NAME="tts.exe"
fi
mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd -- "$OUTPUT_DIR" && pwd)"

(
  cd "$SCRIPT_DIR"
  GOOS="$TARGET_OS" \
    GOARCH="$TARGET_ARCH" \
    CGO_ENABLED=0 \
    go build -trimpath -ldflags="-s -w" -o "$OUTPUT_DIR/$BINARY_NAME" .
)

printf 'Built %s\n' "$OUTPUT_DIR/$BINARY_NAME"
