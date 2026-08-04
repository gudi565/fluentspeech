#!/usr/bin/env bash
#
# Build a statically-linked whisper.cpp XCFramework for FluentSpeech.
#
# ARCHITECTURE.md §11.3 / README integration point #1: whisper.cpp is pinned to a specific tag
# (v1.7.4) and built as a STATIC XCFramework so `disable-library-validation` stays FALSE (no unsigned
# dylibs). The matching CWhisper SPM module wrapper then resolves `import CWhisper` and the
# `CWhisperBackend` in Transcription/TranscriptionEngine.swift compiles live.
#
# What changed vs. the naive version: whisper.cpp produces SEPARATE static libs
# (libwhisper.a + libggml*.a), but an XCFramework `-library` entry takes ONE .a per slice. So we
# `libtool -static` them into a single libwhisper.a per arch before packaging.
#
# Usage:
#   scripts/build-whisper-xcframework.sh            # arm64 only (Apple Silicon) — fastest
#   WHISPER_BUILD_INTEL=1 scripts/build-whisper-xcframework.sh   # also build x86_64 slice
#
set -euo pipefail

TAG="${WHISPER_TAG:-v1.9.1}"
REPO="${WHISPER_REPO:-https://github.com/ggml-org/whisper.cpp.git}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR="$ROOT/vendor"
OUT="$ROOT/Vendor/whisper.xcframework"
LIBS="$ROOT/Vendor/_libs"

# arm64 by default (works on this Apple Silicon Mac). Opt in to Intel for distribution.
ARCHES=("arm64")
if [ "${WHISPER_BUILD_INTEL:-0}" = "1" ]; then ARCHES+=("x86_64"); fi

command -v cmake      >/dev/null 2>&1 || { echo "✗ 需要 cmake";                exit 1; }
command -v xcodebuild >/dev/null 2>&1 || { echo "✗ 需要 Xcode CLT";            exit 1; }
command -v libtool    >/dev/null 2>&1 || { echo "✗ 需要 libtool (Xcode 自带)"; exit 1; }

echo "==> 克隆 whisper.cpp @ $TAG"
mkdir -p "$VENDOR"
if [ ! -d "$VENDOR/whisper.cpp" ]; then
  git clone --depth 1 --branch "$TAG" "$REPO" "$VENDOR/whisper.cpp"
else
  (cd "$VENDOR/whisper.cpp" && git fetch --depth 1 origin "$TAG" && git checkout "$TAG")
fi

cd "$VENDOR/whisper.cpp"

# Stage a clean headers dir: whisper.h (repo include/) + ggml headers (ggml/include/) + modulemap.
HDRS="$LIBS/headers"
rm -rf "$LIBS"; mkdir -p "$HDRS"
cp include/*.h       "$HDRS"/ 2>/dev/null || true
cp ggml/include/*.h  "$HDRS"/ 2>/dev/null || true
# Embedded modulemap so the static-lib XCFramework exposes module `CWhisper` to SPM. No `link`
# directives: the binary-target dependency already links libwhisper.a; ggml is merged into it.
cat > "$HDRS/module.modulemap" <<'EOF'
module CWhisper {
    umbrella header "whisper.h"
    export *
}
EOF
echo "   headers: $(ls "$HDRS" | tr '\n' ' ')"

build_slice () {
  local arch="$1"
  local bdir="build-$arch"
  # GGML_METAL defaults ON (v1.9.1 fixed the embedded shader compile on macOS 26). On M1 Pro, small
  # runs at RTF ≈ 0.07 on GPU vs ≈ 0.4-0.6 on CPU. (v1.7.4's Metal shaders failed on the macOS 26
  # Metal toolchain — that's why we bumped to v1.9.1.) Set WHISPER_METAL=0 to force CPU.
  local metal="${WHISPER_METAL:-1}"
  echo "==> 构建 $arch (静态, Metal=${metal})"
  rm -rf "$bdir"
  cmake -S . -B "$bdir" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    -DCMAKE_OSX_ARCHITECTURES="$arch" \
    -DBUILD_SHARED_LIBS=OFF \
    -DWHISPER_BUILD_TESTS=OFF \
    -DWHISPER_BUILD_EXAMPLES=OFF \
    -DWHISPER_BUILD_SERVER=OFF \
    -DGGML_METAL="${metal}" \
    -DGGML_BLAS=OFF
  cmake --build "$bdir" --config Release -j

  mkdir -p "$LIBS/$arch"
  local merged="$LIBS/$arch/libwhisper.a"
  local collected=()
  # whisper lib
  [ -f "$bdir/src/libwhisper.a" ] && collected+=("$bdir/src/libwhisper.a") || {
    echo "✗ 找不到 libwhisper.a ($arch)"; exit 1; }
  # all ggml libs (names vary by version: libggml.a / libggml-base.a / libggml-cpu.a / libggml-metal.a …)
  while IFS= read -r f; do collected+=("$f"); done < <(find "$bdir/ggml" -name 'libggml*.a')

  echo "   合并静态库 → libwhisper.a (${#collected[@]} 个)"
  libtool -static -o "$merged" "${collected[@]}"
  echo "   ✔ $arch → $merged ($(du -h "$merged" | cut -f1))"
}

for a in "${ARCHES[@]}"; do build_slice "$a"; done

echo "==> 打包 XCFramework"
rm -rf "$OUT"
ARGS=()
for a in "${ARCHES[@]}"; do
  ARGS+=(-library "$LIBS/$a/libwhisper.a" -headers "$HDRS")
done
xcodebuild -create-xcframework "${ARGS[@]}" -output "$OUT"

echo
echo "✔ 完成：$OUT"
echo
echo "Package.swift 已接入 .binaryTarget(name: \"CWhisper\", path: \"$OUT\")，无需手动改。"
echo "模型：首次运行 App 或 ModelManager.download() 拉取 ggml-small.bin 到"
echo "      ~/Library/Application Support/FluentSpeech/models/（或手动 curl 放入）。"
echo "验证：swift run WhisperSmokeTest <16k-mono-wav>  → 应输出简体中文 + RTF。"
