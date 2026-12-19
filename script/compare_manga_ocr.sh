#!/usr/bin/env bash
# Usage: script/compare_manga_ocr.sh IMAGE --output REPORT.json [--model-dir DIR] [--download-models]
# Tests: script/compare_manga_ocr.sh --test (no model downloads or inference)
set -euo pipefail
cd "$(dirname "$0")/.."
PRODUCTS="${HOSHI_TEST_PRODUCTS:-}"
if [[ -z "$PRODUCTS" ]]; then
  PRODUCTS="$(ls -dt .build/xcode-derived-data*/Build/Products/Debug 2>/dev/null | head -n 1 || true)"
fi
[[ -f "$PRODUCTS/OnnxRuntimeBindings.o" ]] || { echo 'Build Niratan first, or set HOSHI_TEST_PRODUCTS.' >&2; exit 1; }
PRODUCTS="$(cd "$PRODUCTS" && pwd)"
FRAMEWORK_DIR="$PWD/.build/xcode-source-packages/artifacts/onnxruntime-swift-package-manager/onnxruntime/onnxruntime.xcframework/macos-arm64_x86_64"
[[ -d "$FRAMEWORK_DIR/onnxruntime.framework" ]] || { echo 'Missing ONNX Runtime macOS framework.' >&2; exit 1; }
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/niratan-ocr-compare.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT
SOURCES=()
for file in Features/Manga/OCR/*.swift; do
  case "$file" in *ComparisonView.swift) continue ;; esac
  SOURCES+=("$file")
done
EXTRA_TEST_SOURCES=()
MAIN=script/compare_manga_ocr.swift
if [[ "${1:-}" == --test ]]; then MAIN=script/test_manga_ocr_providers.swift; EXTRA_TEST_SOURCES+=(script/test_manga_paddle_progress.swift script/test_manga_region_failures.swift script/test_manga_oxr_columns.swift); shift; fi
xcrun swiftc -parse-as-library -swift-version 6 -enable-bare-slash-regex \
  -target "$(uname -m)-apple-macos26.0" \
  -module-cache-path "$WORK_DIR/module-cache" \
  -Xcc "-fmodule-map-file=$PRODUCTS/../../Intermediates.noindex/GeneratedModuleMaps/OnnxRuntimeBindings.modulemap" \
  -F "$FRAMEWORK_DIR" -framework onnxruntime -Xlinker -rpath -Xlinker "$FRAMEWORK_DIR" \
  -lc++ "$PRODUCTS/OnnxRuntimeBindings.o" "${SOURCES[@]}" Models/Manga.swift NativeMac/DevelopmentDataIsolation.swift "$MAIN" ${EXTRA_TEST_SOURCES[@]+"${EXTRA_TEST_SOURCES[@]}"} -o "$WORK_DIR/compare"
"$WORK_DIR/compare" "$@"
