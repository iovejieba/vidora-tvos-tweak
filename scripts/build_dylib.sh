#!/usr/bin/env bash
# build_dylib.sh — 交叉编译 VidoraBypass.dylib（不需要 macOS）
#
# 依赖：zig 0.13.x（自带 clang 18 + lld）、theos/sdks 的 AppleTVOS12.4.sdk
#
# 关键坑（按踩过的顺序）：
#   1. zig 认 `aarch64-tvos`，不认 `arm64e-apple-tvos`
#   2. 但 zig 的链接器**不认** `aarch64-tvos`，报
#        error: unable to find libSystem system library
#      它的 libc/darwin/libSystem.tbd 只声明 macos/maccatalyst，且 zig 不支持 -Wl,-undefined
#      在 tvos 平台上解析 tbd 的 reexport 链
#   3. 解法：编译用 tvos，链接先用 aarch64-macos（同源码同 SDK 头），
#      再把产物的 BUILD_VERSION.platform 改 1→3、cpusubtype 改 0→2(arm64e)
#   4. 还要先把 .o 的 platform 临时改成 macos，否则 lld 拒绝
#        error: invalid platform: aarch64-tvos
#
# 用法：
#   ZIG=/path/to/zig SDK=/path/to/AppleTVOS12.4.sdk ./build_dylib.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
ZIG="${ZIG:-zig}"
SDK="${SDK:-$ROOT/build/sdks/AppleTVOS12.4.sdk}"
OUT="${OUT:-$ROOT/build}"
NAME="VidoraBypass"
FW="$SDK/System/Library/Frameworks"
INC="$SDK/usr/include"

mkdir -p "$OUT/obj"

echo "[1/4] 编译（tvos，只出 .o）"
"$ZIG" cc -target aarch64-tvos.15.0 \
  -isysroot "$SDK" -I"$INC" -F"$FW" \
  -fobjc-arc -O2 -Wno-unused-function -Wno-nullability-completeness \
  -c -o "$OUT/obj/$NAME.o" "$ROOT/src/$NAME.mm"

echo "[2/4] .o 的 BUILD_VERSION.platform 临时改 macos（否则 lld 拒收）"
python - "$OUT/obj/$NAME.o" "$OUT/obj/${NAME}_mac.o" <<'PY'
import struct, sys
src, dst = sys.argv[1], sys.argv[2]
d = bytearray(open(src, 'rb').read())
n = struct.unpack_from('<I', d, 16)[0]
off = 32
for _ in range(n):
    cmd, cs = struct.unpack_from('<II', d, off)
    if cmd == 0x32:                       # LC_BUILD_VERSION
        struct.pack_into('<I', d, off + 8, 1)   # platform -> macOS
    off += cs
open(dst, 'wb').write(d)
print('     ok')
PY

echo "[3/4] 链接（aarch64-macos + dynamic_lookup）"
"$ZIG" cc -target aarch64-macos -dynamiclib -nostdlib \
  -Wl,-undefined,dynamic_lookup \
  -Wl,-install_name,@rpath/$NAME.dylib \
  -o "$OUT/${NAME}_mac.dylib" "$OUT/obj/${NAME}_mac.o"

echo "[4/4] 改回 tvOS / arm64e 并校验"
python - "$OUT/${NAME}_mac.dylib" "$OUT/$NAME.dylib" <<'PY'
import struct, sys
src, dst = sys.argv[1], sys.argv[2]
d = bytearray(open(src, 'rb').read())
magic, cpu, sub, ft, n, sc, fl, r = struct.unpack_from('<IiiIIIII', d, 0)
assert magic == 0xFEEDFACF and cpu == 0x0100000C, (hex(magic), hex(cpu))
off = 32
for _ in range(n):
    cmd, cs = struct.unpack_from('<II', d, off)
    if cmd == 0x32:                                  # LC_BUILD_VERSION
        struct.pack_into('<I', d, off + 8, 3)        # tvOS
        struct.pack_into('<I', d, off + 12, 0x0F0000)  # minos 15.0
        struct.pack_into('<I', d, off + 16, 0x0F0000)  # sdk   15.0
    off += cs
struct.pack_into('<i', d, 8, 2)                      # cpusubtype -> arm64e
open(dst, 'wb').write(d)

# 复核
d = open(dst, 'rb').read()
magic, cpu, sub, ft, n, sc, fl, r = struct.unpack_from('<IiiIIIII', d, 0)
off = 32
plat, minos, idname = None, None, None
for _ in range(n):
    cmd, cs = struct.unpack_from('<II', d, off)
    if cmd == 0x32:
        plat = struct.unpack_from('<I', d, off + 8)[0]
        minos = struct.unpack_from('<I', d, off + 12)[0]
    if cmd == 0x0D:
        no = struct.unpack_from('<I', d, off + 8)[0]
        idname = d[off + no:off + cs].split(b'\0')[0].decode()
    off += cs
assert off == 32 + sc, 'load command 链断裂'
assert plat == 3 and sub == 2, (plat, sub)
print('     %s: arm64e tvOS %d.%d  id=%s  %d B'
      % (dst.split('/')[-1], minos >> 16, (minos >> 8) & 0xFF, idname, len(d)))
PY

echo "done -> $OUT/$NAME.dylib"
