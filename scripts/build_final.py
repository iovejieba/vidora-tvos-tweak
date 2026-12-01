#!/usr/bin/env python3
"""
build_final.py — 一条命令出最终包

顺序很关键（踩过坑）：
  1. 先修 LC_DYLD_INFO_ONLY   ← 必须最先，否则后面所有偏移都基于坏结构
  2. 再打 AOB（6 处）
  3. 最后注入 LC_LOAD_DYLIB
  4. 可选剥离 appex、可选改 bundle id

为什么不复用 patch_vidora.py：
  那个脚本把「删两条假命令」当成独立修复，实际上那两条命令的载荷是
  dyld_info 丢失的字段，删了不补 → dyld prepare 阶段 bad bind opcode。

用法：
  python build_final.py --ipa "Vidora (tvOS)_1.0.7.ipa" \
      --dylib VidoraBypass.dylib --out final.ipa \
      [--bundle-id com.xxx] [--keep-plugins]
"""
import argparse
import hashlib
import os
import plistlib
import struct
import sys
import zipfile

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0x0C
LC_SYMTAB = 0x02
LC_DYSYMTAB = 0x0B
LC_CODE_SIGNATURE = 0x1D
LC_DYLD_INFO_ONLY = 0x80000033
LC_DYLD_EXPORTS_TRIE = 0x80000034
LC_VERSION_MIN_MACOSX = 0x26
LC_UNKNOWN_0x29 = 0x29

DROPPABLE = {"com.apple.tv-top-shelf", "com.apple.widgetkit-extension",
             "com.apple.intents-service", "com.apple.share-services"}

# (名字, 签名, [(块内偏移, 原值, 新值)])
AOB = [
    ("CloudKitDatabase.automatic #1",
     "c00280d20000faf2bf307a94e80317aac9307a94a8477a94b40354f8e80314aa",
     [(16, 0x947A30C9, 0x947A30C6)]),
    ("CloudKitDatabase.automatic #2",
     "a82300d1150110f8b40353f8e80314aa8c307a94e80318aa81307a94a84300d1",
     [(16, 0x947A308C, 0x947A3089)]),
    ("hasPro -> true",
     "ff4301d1f85f01a9f65702a9f44f03a9fd7b04a9fd030191"
     "f30314aa609800d0004015913cf24994f60300aa28d400b0",
     [(0, 0xD10143FF, 0x52800020), (4, 0xA9015FF8, 0xD65F03C0)]),
    ("needsPaywall -> false",
     "ff4302d1fc6f03a9fa6704a9f85f05a9f65706a9f44f07a9"
     "fd7b08a9fd030291f50314aabc110094c00f00b4f90300aa",
     [(0, 0xD10243FF, 0x52800000), (4, 0xA9036FFC, 0xD65F03C0)]),
    ("localTier -> 3",
     "ff0303d1fc6f06a9fa6707a9f85f08a9f65709a9f44f0aa9"
     "fd7b0ba9fdc30291ca160094e00700f9200100b4e02f00f9",
     [(0, 0xD10303FF, 0x52800060), (4, 0xA9066FFC, 0xD65F03C0)]),
    ("tierOf -> 3",
     "f657bda9f44f01a9fd7b02a9fd830091f30301aaf40300aa"
     "350380d21500faf288aa009008411591088100d1010141b2",
     [(0, 0xA9BD57F6, 0x52800060), (4, 0xA9014FF4, 0xD65F03C0)]),
]


def cmds(d):
    n = struct.unpack_from("<I", d, 16)[0]
    out, off = [], 32
    for _ in range(n):
        cmd, cs = struct.unpack_from("<II", d, off)
        out.append((off, cmd, cs))
        off += cs
    return out


# --------------------------------------------------------------------------
# 1. 修 dyld_info
# --------------------------------------------------------------------------
def fix_dyld(d):
    d = bytearray(d)
    ncmds, sc = struct.unpack_from("<II", d, 16)
    off = 32
    di_off = di_cs = None
    sym = trie = None
    bogus = []
    for _ in range(ncmds):
        cmd, cs = struct.unpack_from("<II", d, off)
        if cmd == LC_DYLD_INFO_ONLY:
            di_off, di_cs = off, cs
        elif cmd == LC_SYMTAB:
            sym = struct.unpack_from("<IIII", d, off + 8)
        elif cmd == LC_DYLD_EXPORTS_TRIE:
            trie = struct.unpack_from("<II", d, off + 8)
        elif cmd in (LC_VERSION_MIN_MACOSX, LC_UNKNOWN_0x29):
            bogus.append((off, cmd, struct.unpack_from("<II", d, off + 8)))
        off += cs

    if di_off is None:
        raise SystemExit("缺 LC_DYLD_INFO_ONLY")
    if di_cs == 48:
        return d, False

    symoff, nsyms, stroff, strsize = sym
    trie_off, trie_size = trie
    rebase_off, rebase_size = struct.unpack_from("<II", d, di_off + 8)

    bind_off = bind_size = None
    for boff, cmd, (v, s) in bogus:
        if cmd == LC_VERSION_MIN_MACOSX:
            bind_off, bind_size = v, s
    if bind_off is None:
        bind_off = rebase_off + rebase_size
        bind_size = symoff - bind_off

    # weak/lazy 数据已并进 bind；两段 size 都是 0
    weak_off, weak_size = symoff, 0
    lazy_off, lazy_size = stroff, 0

    # 先把 SYMTAB/DYSYMTAB 原件拷出来（dyld 会盖住它们）
    special = {}
    snap = cmds(d)
    for coff, cmd, ccs in snap:
        if cmd in (LC_SYMTAB, LC_DYSYMTAB):
            special[cmd] = bytes(d[coff:coff + ccs])

    struct.pack_into("<II", d, di_off, LC_DYLD_INFO_ONLY, 48)
    struct.pack_into("<IIIIIIIIII", d, di_off + 8,
                     rebase_off, rebase_size, bind_off, bind_size,
                     weak_off, weak_size, lazy_off, lazy_size,
                     trie_off, trie_size)

    skip = {b[0] for b in bogus}
    blocks = []
    for coff, cmd, ccs in snap:
        if coff in skip or cmd in (LC_SYMTAB, LC_DYSYMTAB):
            continue
        if coff == di_off:
            blocks.append(bytes(d[coff:coff + 48]))
        else:
            blocks.append(bytes(d[coff:coff + ccs]))
        if cmd == LC_DYLD_INFO_ONLY:
            if LC_SYMTAB in special:
                blocks.append(special[LC_SYMTAB])
            if LC_DYSYMTAB in special:
                blocks.append(special[LC_DYSYMTAB])

    blob = b"".join(blocks)
    old_end = 32 + sc
    d[32:old_end] = b"\0" * (old_end - 32)
    d[32:32 + len(blob)] = blob
    struct.pack_into("<II", d, 16, len(blocks), len(blob))

    # 复核
    o = 32
    for _ in range(len(blocks)):
        _, c2 = struct.unpack_from("<II", d, o)
        o += c2
    if o != 32 + len(blob):
        raise SystemExit("chain 重建失败")
    return d, True


# --------------------------------------------------------------------------
# 2. AOB
# --------------------------------------------------------------------------
def apply_aob(d):
    d = bytearray(d)
    done = 0
    for name, sig_hex, subs in AOB:
        sig = bytes.fromhex(sig_hex)
        hits, i = [], 0
        while True:
            i = bytes(d).find(sig, i)
            if i < 0:
                break
            hits.append(i)
            i += 1
        if len(hits) != 1:
            raise SystemExit("[%s] 命中 %d 处（要求 1）" % (name, len(hits)))
        base = hits[0]
        for inner, orig, new in subs:
            p = base + inner
            cur = struct.unpack_from("<I", d, p)[0]
            if cur != orig:
                raise SystemExit("[%s] @%#x %08X != %08X" % (name, p, cur, orig))
            struct.pack_into("<I", d, p, new)
        done += 1
    return d, done


# --------------------------------------------------------------------------
# 3. 注入 dylib
# --------------------------------------------------------------------------
def inject(d, dylib_name):
    d = bytearray(d)
    n, sc = struct.unpack_from("<II", d, 16)
    lc_end = 32 + sc
    first = None
    off = 32
    for _ in range(n):
        cmd, cs = struct.unpack_from("<II", d, off)
        if cmd == LC_SEGMENT_64:
            nsects = struct.unpack_from("<I", d, off + 64)[0]
            for k in range(nsects):
                p = off + 72 + k * 80
                s_off = struct.unpack_from("<I", d, p + 48)[0]
                sz = struct.unpack_from("<Q", d, p + 40)[0]
                if s_off and sz and (first is None or s_off < first):
                    first = s_off
        off += cs
    first = first or 0x4000
    path = ("@rpath/" + dylib_name).encode() + b"\0"
    need = (24 + len(path) + 7) & ~7
    if lc_end + need > first:
        raise SystemExit("头部 slack 不足: %d < %d" % (first - lc_end, need))
    blob = bytearray(need)
    struct.pack_into("<IIIIII", blob, 0, LC_LOAD_DYLIB, need, 24, 2, 0x10000, 0x10000)
    blob[24:24 + len(path)] = path
    d[lc_end:lc_end + need] = blob
    struct.pack_into("<II", d, 16, n + 1, sc + need)
    return d


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ipa", required=True)
    ap.add_argument("--dylib")
    ap.add_argument("--out", required=True)
    ap.add_argument("--bundle-id")
    ap.add_argument("--keep-plugins", action="store_true")
    a = ap.parse_args()

    z = zipfile.ZipFile(a.ipa)
    app = None
    for n in z.namelist():
        if n.startswith("Payload/") and n.endswith(".app/") and n.count("/") == 2:
            app = n
            break
    if not app:
        raise SystemExit("找不到 Payload/*.app")
    exe = app + "Vidora"
    raw = z.read(exe)
    print("输入 %s  %d B" % (exe, len(raw)))

    d, fixed = fix_dyld(raw)
    print("[1] LC_DYLD_INFO_ONLY: %s" % ("已修复 -> 48 字节" if fixed else "本就正常"))

    d, n = apply_aob(d)
    print("[2] AOB: %d/6" % n)

    dylib_bytes = None
    if a.dylib:
        dylib_bytes = open(a.dylib, "rb").read()
        name = os.path.basename(a.dylib)
        d = inject(d, name)
        print("[3] 注入 @rpath/%s (%d B)" % (name, len(dylib_bytes)))
    else:
        print("[3] 跳过注入")

    d = bytes(d)

    # 剥离 appex
    drop = []
    if not a.keep_plugins:
        for n in z.namelist():
            if app + "PlugIns/" in n and n.endswith(".appex/"):
                info = app + "PlugIns/" + n[len(app) + 8:].split("/")[0] + "/Info.plist"
                try:
                    pi = plistlib.loads(z.read(info))
                    point = (pi.get("NSExtension") or {}).get("NSExtensionPointIdentifier")
                except Exception:
                    point = None
                if point in DROPPABLE:
                    drop.append(n)

    zo = zipfile.ZipFile(a.out, "w", zipfile.ZIP_DEFLATED)
    cnt = 0
    for it in z.infolist():
        fn = it.filename
        if fn.startswith(app + "_CodeSignature/"):
            continue
        if any(fn.startswith(x) or fn == x.rstrip("/") for x in drop):
            continue
        if fn == exe:
            zo.writestr(it, d)
        elif fn == app + "Info.plist" and a.bundle_id:
            pi = plistlib.loads(z.read(fn))
            old = pi.get("CFBundleIdentifier")
            pi["CFBundleIdentifier"] = a.bundle_id
            for u in (pi.get("CFBundleURLTypes") or []):
                if u.get("CFBundleURLName") == old:
                    u["CFBundleURLName"] = a.bundle_id
            zo.writestr(it, plistlib.dumps(pi))
        else:
            zo.writestr(it, z.read(fn))
        cnt += 1
    if dylib_bytes:
        zo.writestr(app + "Frameworks/" + os.path.basename(a.dylib), dylib_bytes)
        cnt += 1
    zo.close()

    print("\n输出 %s（%d 条目，%d B）" % (a.out, cnt, os.path.getsize(a.out)))
    print("  主二进制 md5 %s" % hashlib.md5(d).hexdigest())
    print("  剥离扩展 %d 个" % len(drop))

    # 终检
    zz = zipfile.ZipFile(a.out)
    d2 = zz.read(exe)
    n2, sc2 = struct.unpack_from("<II", d2, 16)
    off = 32
    di_ok = False
    for _ in range(n2):
        cmd, cs = struct.unpack_from("<II", d2, off)
        if cmd == LC_DYLD_INFO_ONLY and cs == 48:
            di_ok = True
        off += cs
    assert off == 32 + sc2, "chain BAD"
    assert di_ok, "dyld_info BAD"
    print("  终检：chain OK，dyld_info 48 B，zip %s"
          % ("OK" if zz.testzip() is None else "BAD"))


if __name__ == "__main__":
    main()
