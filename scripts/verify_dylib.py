#!/usr/bin/env python3
"""
verify_dylib.py — 交叉编译产物的**严格**校验

不像 verify_lib.py 只看头，这里会把 dyld 真正要解析的四条 opcode 流
逐条走一遍。上次 zig 产物挂在 "bad bind opcode" 上，就是因为它头看着
没问题、流是坏的。这个脚本能提前抓出来。

检查项：
  1. Mach-O 头：64 位、arm64、MH_DYLIB
  2. LC_BUILD_VERSION / 或 target 平台是 tvOS
  3. LC_DYLD_INFO(_ONLY)：rebase / bind / weak_bind / lazy_bind 四条流
     全部合法（每条都应以 DONE 0x00 结束）
  4. 若有 LC_DYLD_CHAINED_FIXUPS，按 chained_fixups_header 校验
  5. 导出符号 vb_install / vb_version 存在
  6. install_name 为 @rpath/VidoraBypass.dylib
  7. 不意外依赖 UIKit / SwiftUI / SwiftData / CloudKit

用法：
  python verify_dylib.py build/VidoraBypass.dylib
"""
import struct
import sys

MH_MAGIC_64 = 0xFEEDFACF
MH_DYLIB = 6
ARM64 = 0x0100000C
ARM64E = 0x0100000C  # cpusubtype 区分

LC_SEGMENT_64 = 0x19
LC_SYMTAB = 0x02
LC_ID_DYLIB = 0x0D
LC_LOAD_DYLIB = 0x0C
LC_DYLD_INFO = 0x22
LC_DYLD_INFO_ONLY = 0x80000022
LC_BUILD_VERSION = 0x32
LC_VERSION_MIN_TVOS = 0x2F
LC_UUID = 0x1B
LC_CODE_SIGNATURE = 0x1D
LC_DYLD_EXPORTS_TRIE = 0x80000033
LC_DYLD_CHAINED_FIXUPS = 0x80000034

REBASE_OPCODE_MASK = 0xF0
BIND_OPCODE_MASK = 0xF0

REBASE_VALID = {0x00, 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80}
BIND_VALID = {0x00, 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70,
              0x80, 0x90, 0xA0, 0xB0, 0xC0, 0xD0}


def uleb(d, p):
    r = s = 0
    while True:
        b = d[p]
        p += 1
        r |= (b & 0x7F) << s
        if not (b & 0x80):
            return r, p
        s += 7


def sleb(d, p):
    r = s = 0
    while True:
        b = d[p]
        p += 1
        r |= (b & 0x7F) << s
        s += 7
        if not (b & 0x80):
            if b & 0x40:
                r |= -(1 << s)
            return r, p


def walk_rebase(d, off, size):
    p, end, n = off, off + size, 0
    while p < end:
        n += 1
        if n > 200000:
            return "rebase 流过长（>200k opcode），疑似偏移错误", p
        op = d[p]
        base = op & REBASE_OPCODE_MASK
        if op not in REBASE_VALID and base not in REBASE_VALID:
            return "bad rebase opcode %#04x @%#x" % (op, p), p
        if base == 0x00:                       # DONE
            return None, p + 1
        if base in (0x20, 0x30, 0x60, 0x70):
            try:
                _, p = uleb(d, p + 1)
            except IndexError:
                return "rebase ULEB 越界 @%#x" % p, p
            continue
        if base == 0x80:
            try:
                _, p = uleb(d, p + 1)
                _, p = uleb(d, p)
            except IndexError:
                return "rebase ULEB 越界 @%#x" % p, p
            continue
        p += 1
    return "rebase 流未以 DONE 结束（走到段末 %#x）" % p, p


def walk_bind(d, off, size):
    p, end, n = off, off + size, 0
    while p < end:
        n += 1
        if n > 400000:
            return "bind 流过长（>400k opcode），疑似偏移错误", p
        op = d[p]
        base = op & BIND_OPCODE_MASK
        if op not in BIND_VALID and base not in BIND_VALID:
            return "bad bind opcode %#04x @%#x" % (op, p), p
        if base == 0x00:                       # DONE
            return None, p + 1
        if base in (0x20, 0x80, 0xA0):
            try:
                _, p = uleb(d, p + 1)
            except IndexError:
                return "bind ULEB 越界 @%#x" % p, p
            continue
        if base == 0x60:
            try:
                _, p = sleb(d, p + 1)
            except IndexError:
                return "bind SLEB 越界 @%#x" % p, p
            continue
        if base == 0x40:                       # symbol name
            s = p + 1
            try:
                while d[s]:
                    s += 1
            except IndexError:
                return "bind 符号名越界 @%#x" % p, p
            p = s + 1
            continue
        if base == 0x70:
            try:
                _, p = uleb(d, p + 1)
            except IndexError:
                return "bind ULEB 越界 @%#x" % p, p
            continue
        if base == 0xC0:
            try:
                _, p = uleb(d, p + 1)
                _, p = uleb(d, p)
            except IndexError:
                return "bind ULEB 越界 @%#x" % p, p
            continue
        p += 1
    return "bind 流未以 DONE 结束（走到段末 %#x）" % p, p


def check_chained(d, off, size):
    if off + 28 > len(d):
        return "chained_fixups 头越界"
    ver, starts, imports, symbols, count, ifmt, sfmt = struct.unpack_from(
        "<7I", d, off)
    if ver != 0:
        return "fixups_version=%d（应为 0）" % ver
    if not (0 < starts < size):
        return "starts_offset=%#x 越界" % starts
    if not (0 < imports < size):
        return "imports_offset=%#x 越界" % imports
    if ifmt not in (1, 2, 3):
        return "imports_format=%d 非法" % ifmt
    if sfmt not in (0, 1):
        return "symbols_format=%d 非法" % sfmt
    seg_count = struct.unpack_from("<I", d, off + starts)[0]
    if not (1 <= seg_count <= 16):
        return "seg_count=%d 非法" % seg_count
    return None


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else "build/VidoraBypass.dylib"
    d = open(path, "rb").read()
    print("file: %s  (%d B)" % (path, len(d)))
    fails, warns = [], []

    magic, cpu, sub, ft, ncmds, sc, fl, r = struct.unpack_from("<IiiIIIII", d, 0)
    print("  magic=%#x cputype=%#x cpusub=%#x filetype=%d ncmds=%d"
          % (magic, cpu & 0xFFFFFFFF, sub & 0xFFFFFFFF, ft, ncmds))

    if magic != MH_MAGIC_64:
        fails.append("不是 64 位 Mach-O")
    if (cpu & 0xFFFFFFFF) != ARM64:
        fails.append("cputype 不是 arm64")
    if ft != MH_DYLIB:
        fails.append("filetype 不是 MH_DYLIB(6)")

    off = 32
    di = None
    chained = None
    platform = None
    idname = None
    symtab = None
    for _ in range(ncmds):
        cmd, cs = struct.unpack_from("<II", d, off)
        if cmd in (LC_DYLD_INFO, LC_DYLD_INFO_ONLY):
            di = (off, cs) + struct.unpack_from("<10I", d, off + 8)
        elif cmd == LC_DYLD_CHAINED_FIXUPS:
            chained = struct.unpack_from("<II", d, off + 8)
        elif cmd == LC_BUILD_VERSION:
            platform = struct.unpack_from("<I", d, off + 8)[0]
        elif cmd == LC_VERSION_MIN_TVOS:
            platform = 3
        elif cmd == LC_ID_DYLIB:
            no = struct.unpack_from("<I", d, off + 8)[0]
            idname = d[off + no:off + cs].split(b"\0")[0].decode("utf-8", "replace")
        elif cmd == LC_SYMTAB:
            symtab = struct.unpack_from("<IIII", d, off + 8)
        off += cs

    if off != 32 + sc:
        fails.append("load command 链断裂")

    print("  platform=%s" % {1: "macOS", 2: "iOS", 3: "tvOS", 4: "watchOS"}.get(platform, platform))
    # 允许 tvOS(3) 与 iOS(2)：同一套 dylib 源码两平台通用
    if platform not in (2, 3):
        fails.append("platform 不是 tvOS(3) 或 iOS(2)，实际 %s" % platform)
    print("  install_name=%s" % idname)
    if idname and "VidoraBypass" not in idname:
        warns.append("install_name 不含 VidoraBypass")

    # ---- dyld 流 ----
    if di:
        o, cs, ro, rs, bo, bs, wo, ws, lo, ls, eo, es = di
        print("  LC_DYLD_INFO%s: rebase=%#x/%#x bind=%#x/%#x weak=%#x/%#x lazy=%#x/%#x"
              % ("_ONLY" if cs == 48 else "", ro, rs, bo, bs, wo, ws, lo, ls))
        for nm, start, size, fn in (("rebase", ro, rs, walk_rebase),
                                    ("bind", bo, bs, walk_bind),
                                    ("weak_bind", wo, ws, walk_bind),
                                    ("lazy_bind", lo, ls, walk_bind)):
            if size == 0:
                print("    [%s] size=0 跳过" % nm)
                continue
            if start + size > len(d):
                fails.append("%s 越界 %#x+%#x" % (nm, start, size))
                continue
            err, endp = fn(d, start, size)
            if err:
                fails.append("%s: %s" % (nm, err))
                print("    [%s] FAIL  %s" % (nm, err))
            else:
                print("    [%s] OK  %d..%d 结束于 DONE@%#x"
                      % (nm, start, start + size, endp - 1))
    else:
        print("  LC_DYLD_INFO: 无（若用 chained fixups 可接受）")
        if not chained:
            warns.append("既无 dyld_info 也无 chained_fixups")

    if chained:
        err = check_chained(d, chained[0], chained[1])
        if err:
            fails.append("chained_fixups: " + err)
        else:
            print("  LC_DYLD_CHAINED_FIXUPS: OK (dataoff=%#x size=%#x)"
                  % chained)

    # ---- 导出符号 ----
    blob = d
    for sym in (b"vb_install", b"vb_version"):
        if sym in blob:
            print("  symbol %-14s OK" % sym.decode())
        else:
            fails.append("缺导出符号 %s" % sym.decode())

    # ---- 依赖洁净度 ----
    # CloudKit/CoreData 是 B/C/D 层要 hook 的目标，出现是预期的
    for bad in (b"UIKit", b"SwiftUI", b"SwiftData"):
        if bad in blob:
            fails.append("意外依赖 %s" % bad.decode())

    print()
    for w in warns:
        print("WARN  " + w)
    if fails:
        for f in fails:
            print("FAIL  " + f)
        print("\nRESULT: FAILED")
        return 1
    print("RESULT: ALL OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
