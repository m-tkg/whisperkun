#!/usr/bin/env bash
# mlx-swift の Metal シェーダを default.metallib にコンパイルする。
#
# Xcode 27 以降の SwiftPM（新ビルドシステム）は mlx-swift_Cmlx.bundle に default.metallib を自動生成するが、
# Xcode 26 系（CI の macos-26 ランナー）の従来ビルドシステムは .metal をコンパイルしない。
# その場合に bundle.sh から呼び、同じソース（mlx-generated/metal）から MLX の CMake と同じ設定でビルドする。
#
# 使い方: bash Scripts/build-mlx-metallib.sh <出力先 default.metallib>
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:?usage: build-mlx-metallib.sh <output.metallib>}"
SRC="$ROOT/.build/checkouts/mlx-swift/Source/Cmlx/mlx-generated/metal"
if [[ ! -d "$SRC" ]]; then
  echo "error: $SRC がありません（先に swift build で依存を取得してください）" >&2
  exit 1
fi

# Package.swift の macOS 最小バージョンに合わせる。
MIN_OS="26.0"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

AIRS=()
while IFS= read -r -d '' file; do
  name="$(echo "${file#"$SRC"/}" | tr '/' '_')"
  air="$WORK/${name%.metal}.air"
  xcrun -sdk macosx metal -x metal -Wall -Wextra -fno-fast-math \
    -Wno-c++17-extensions -Wno-c++20-extensions -Wmetal-addr-spaces \
    -mmacosx-version-min="$MIN_OS" -I"$SRC" -c "$file" -o "$air"
  AIRS+=("$air")
done < <(find "$SRC" -name '*.metal' -print0)

mkdir -p "$(dirname "$OUT")"
xcrun -sdk macosx metallib "${AIRS[@]}" -o "$OUT"
echo "built $OUT (${#AIRS[@]} kernels)"
