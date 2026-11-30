#!/usr/bin/env bash
# build_static.sh — 交叉编译 libVidoraBypass.a（不需要 macOS）
#
# 关键点：静态库不经过链接器，所以完全绕开 zig 的
#   error: unable to find libSystem system library
# 只需要 zig cc -c + zig ar。
#
# 用法：
#   ZIG=/path/to/zig SDK=/path/to/AppleTVOS12.4.sdk ./build_static.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
ZIG="${ZIG:-zig}"
SDK="${SDK:-$ROOT/sdks/AppleTVOS12.4.sdk}"
OUT="${OUT:-$ROOT/build}"
NAME="VidoraBypass"

if [ ! -d "$SDK" ]; then
  echo "缺少 SDK: $SDK" >&2
  echo "取法：git clone --filter=blob:none --no-checkout --depth 1 https://github.com/theos/sdks.git" >&2
  echo "      cd sdks && git sparse-checkout init --cone && git sparse-checkout set AppleTVOS12.4.sdk && git checkout" >&2
  exit 1
fi

mkdir -p "$OUT/lib" "$OUT/obj"

echo "[1/4] 编译（aarch64-tvos，只出 .o，不链接）"
"$ZIG" cc -target aarch64-tvos.15.0 \
  -isysroot "$SDK" -I"$SDK/usr/include" -I"$ROOT/include" \
  -O2 -fno-sanitize=all -Wno-nullability-completeness \
  -c -o "$OUT/obj/$NAME.o" "$ROOT/src/$NAME.c"

echo "[2/4] 归档"
rm -f "$OUT/lib/lib$NAME.a"
"$ZIG" ar rcs "$OUT/lib/lib$NAME.a" "$OUT/obj/$NAME.o"

echo "[3/4] 结构校验"
python3 "$HERE/verify_lib.py" "$OUT/lib/lib$NAME.a"

echo "[4/4] 产物"
ls -l "$OUT/lib/lib$NAME.a"
echo "done"
