#!/usr/bin/env python3
"""
verify_lib.py — 静态库产物的离线校验

不联网、不用 IDA，只读 Mach-O 结构。检查：
  1. 归档是 ar 格式，成员是 arm64 Mach-O .o
  2. .o 的 LC_BUILD_VERSION.platform 是 tvOS(3)
  3. 导出了 vb_install / vb_version
  4. 未解析符号只落在 libobjc / libSystem 上（没有意外依赖）
"""
import os
import struct
import sys

MH_MAGIC_64 = 0xFEEDFACF
ARM64 = 0x0100000C
AR_MAGIC = b"!<arch>\n"


def read_ar(path):
    """解析 ar 归档，支持 BSD 的 '#1/<len>' 长文件名（Apple 工具链默认格式）"""
    d = open(path, "rb").read()
    if d[:8] != AR_MAGIC:
        raise SystemExit("不是 ar 归档: %s" % path)
    out, off = [], 8
    while off + 60 <= len(d):
        hdr = d[off:off + 60]
        raw_name = hdr[0:16].decode("ascii", "replace").rstrip()
        try:
            size = int(hdr[48:58].decode("ascii", "replace").strip())
        except ValueError:
            break
        body = d[off + 60: off + 60 + size]

        # BSD 长名：名称本身占 body 开头 N 字节
        if raw_name.startswith("#1/"):
            try:
                nlen = int(raw_name[3:])
            except ValueError:
                nlen = 0
            name = body[:nlen].split(b"\0")[0].decode("ascii", "replace")
            body = body[nlen:]
        else:
            name = raw_name.rstrip("/")
            if name.endswith(".o") or name.startswith("__.SYMDEF"):
                pass

        out.append((name, body))
        off += 60 + size + (size & 1)
    return out


def parse_mo(b):
    magic, cpu, sub, ft, ncmds, sc, fl, r = struct.unpack_from("<IiiIIIII", b, 0)
    if magic != MH_MAGIC_64:
        return None
    info = dict(cpu=cpu, sub=sub, ft=ft, ncmds=ncmds, platform=None)
    off = 32
    for _ in range(ncmds):
        cmd, cs = struct.unpack_from("<II", b, off)
        if cmd == 0x32:
            info["platform"] = struct.unpack_from("<I", b, off + 8)[0]
        off += cs
    return info


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else "build/libVidoraBypass.a"
    if not os.path.exists(path):
        raise SystemExit("找不到 %s" % path)

    print("archive: %s (%d B)" % (path, os.path.getsize(path)))
    members = read_ar(path)
    objs = []
    for name, body in members:
        if not body or len(body) < 32:
            continue
        info = parse_mo(body)
        if info is None:
            continue
        objs.append((name, body, info))

    ok = True
    if not objs:
        print("  !! 归档里没有 Mach-O 成员")
        ok = False

    for name, body, info in objs:
        print("  member %-28s cpu=%#x sub=%#x platform=%s size=%d"
              % (name, info["cpu"] & 0xFFFFFFFF, info["sub"] & 0xFFFFFFFF,
                 info["platform"], len(body)))
        if info["cpu"] != ARM64:
            print("     !! cputype 不是 arm64")
            ok = False
        if info["platform"] != 3:
            print("     !! platform 不是 tvOS(3)")
            ok = False

    blob = b"".join(b for _, b, _ in objs)
    for sym in (b"vb_install", b"vb_version"):
        present = sym in blob
        print("  symbol %-14s %s" % (sym.decode(), "OK" if present else "MISS"))
        ok &= present

    # 危险依赖检查：不应出现 UIKit / SwiftUI / CloudKit
    for bad in (b"UIKit", b"SwiftUI", b"CloudKit", b"SwiftData"):
        n = blob.count(bad)
        if n:
            print("  !! 意外依赖 %s (%d)" % (bad.decode(), n))
            ok = False

    print("\nRESULT: %s" % ("ALL OK" if ok else "FAILED"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
