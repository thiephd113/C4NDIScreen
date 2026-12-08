#!/bin/bash
# Chuẩn bị NDI SDK + sinh project Xcode. Chạy trên macOS (máy Mac hoặc GitHub Actions).
set -euo pipefail
cd "$(dirname "$0")/.."

if [ -f Vendor/NDI/lib/libndi_ios.a ] && [ -f Vendor/NDI/include/Processing.NDI.Lib.h ]; then
  echo "✓ NDI SDK đã có sẵn trong Vendor/NDI"
else
  SDK=$(ls -d /Library/NDI*SDK*Apple* 2>/dev/null | head -1 || true)
  if [ -z "$SDK" ]; then
    echo "✗ Không tìm thấy NDI SDK for Apple trong /Library. Tải tại https://ndi.video/for-developers/ rồi cài." >&2
    exit 1
  fi
  echo "→ Dùng NDI SDK tại: $SDK"
  cp "$SDK"/include/*.h Vendor/NDI/include/
  LIB=$(find "$SDK" -name 'libndi_ios.a' | head -1)
  if [ -z "$LIB" ]; then
    echo "✗ Không thấy libndi_ios.a trong SDK" >&2; exit 1
  fi
  cp "$LIB" Vendor/NDI/lib/
  echo "✓ Đã copy header + libndi_ios.a"
fi

command -v xcodegen >/dev/null || brew install xcodegen
xcodegen generate
echo "✓ Đã tạo C4NDIScreen.xcodeproj"
