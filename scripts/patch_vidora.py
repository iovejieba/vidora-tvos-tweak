#!/usr/bin/env python3
"""
patch_vidora.py — Vidora (tvOS) 1.0.7 自签侧载 + 权限判定处理

三层，按「越少动二进制越好」排序：

  L1  结构层（必做）
      · 摘掉 dump 包尾巴上两条非法 load command（cmd=0x26 / 0x29）
      · 注入 LC_LOAD_DYLIB @rpath/VidoraBypass.dylib，放进 Frameworks/

  L2  AOB 补丁（默认做，可用 --no-aob 关）
      · SwiftData 的 CloudKitDatabase.automatic → .none
        （自签没有 iCloud entitlement，这条不改启动即崩）
      · 权限判定三处 return 常量（hasPro / needPaywall / tier）

  L3  dylib（与 L2 二选一即可，可叠加）
      · App Group 容器重定向 + UserDefaults 家族键通配

所有补丁都用 AOB 签名定位并要求「全文件唯一命中」，
函数换版本后签名失配会报错退出，不会误改。

用法：
  python patch_vidora.py --ipa "Vidora (tvOS)_1.0.7.ipa" \
                         --dylib build/VidoraBypass.dylib \
                         --out build/Vidora_patched.ipa
  python patch_vidora.py --ipa <ipa> --verify-only
"""
import argparse
import hashlib
import os
import struct
import sys
import zipfile

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

MH_MAGIC_64 = 0xFEEDFACF
LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0x0C
LC_CODE_SIGNATURE = 0x1D
LC_VERSION_MIN_MACOSX = 0x26
LC_UNKNOWN_0x29 = 0x29

APP_DIR = "Payload/Vidora.app"
EXE = APP_DIR + "/Vidora"
DYLIB_DEFAULT = "VidoraBypass.dylib"

# ---------------------------------------------------------------------------
# AOB 签名表
#   sig    : 用于定位的原始字节（hex），必须全文件唯一
#   patch  : [(sig 内偏移, 原 4 字节, 新 4 字节, 说明)]
# ---------------------------------------------------------------------------
AOB_PATCHES = [
    # ---- SwiftData：CloudKitDatabase.automatic -> .none（两处） ----
    # 0x10003a770  / 0x10003a864  BL CloudKitDatabase.automatic.getter
    # 目标改为 0x101ec6a88  CloudKitDatabase.none.getter
    (
        "CloudKitDatabase.automatic #1",
        "c00280d20000faf2bf307a94e80317aac9307a94a8477a94b40354f8e80314aa",
        [(16, 0x947A30C9, 0x947A30C6, "BL .automatic -> .none")],
    ),
    (
        "CloudKitDatabase.automatic #2",
        "a82300d1150110f8b40353f8e80314aa8c307a94e80318aa81307a94a84300d1",
        [(16, 0x947A308C, 0x947A3089, "BL .automatic -> .none (回退路径)")],
    ),
    # ---- 权限判定：函数头改成立即返回 ----
    # sub_100C4F964  hasPro()        -> return true
    (
        "hasPro",
        "ff4301d1f85f01a9f65702a9f44f03a9fd7b04a9fd030191"
        "f30314aa609800d0004015913cf24994f60300aa28d400b0",
        [(0, 0xD10143FF, 0x52800020, "sub sp -> mov w0,#1"),
         (4, 0xA9015FF8, 0xD65F03C0, "stp -> ret")],
    ),
    # sub_100C4B388  needsPaywall()  -> return false
    (
        "needsPaywall",
        "ff4302d1fc6f03a9fa6704a9f85f05a9f65706a9f44f07a9"
        "fd7b08a9fd030291f50314aabc110094c00f00b4f90300aa",
        [(0, 0xD10243FF, 0x52800000, "sub sp -> mov w0,#0"),
         (4, 0xA9036FFC, 0xD65F03C0, "stp -> ret")],
    ),
    # sub_100C49F54  localTier()     -> return 3（lifetime 档）
    (
        "localTier",
        "ff0303d1fc6f06a9fa6707a9f85f08a9f65709a9f44f0aa9"
        "fd7b0ba9fdc30291ca160094e00700f9200100b4e02f00f9",
        [(0, 0xD10303FF, 0x52800060, "sub sp -> mov w0,#3"),
         (4, 0xA9066FFC, 0xD65F03C0, "stp -> ret")],
    ),
    # sub_100C73ED0  tierOfProductID(_:) -> return 3
    (
        "tierOf",
        "f657bda9f44f01a9fd7b02a9fd830091f30301aaf40300aa"
        "350380d21500faf288aa009008411591088100d1010141b2",
        [(0, 0xA9BD57F6, 0x52800060, "stp -> mov w0,#3"),
         (4, 0xA9014FF4, 0xD65F03C0, "stp -> ret")],
    ),
]


def align(v, a):
    return (v + a - 1) & ~(a - 1)


class MachO:
    def __init__(self, data):
        self.d = bytearray(data)
        magic, cputype, cpusub, filetype, ncmds, sizeofcmds, flags, res = \
            struct.unpack_from("<IiiIIIII", self.d, 0)
        if magic != MH_MAGIC_64:
            raise SystemExit("不是 64 位 Mach-O")
        self.cputype = cputype
        self.ncmds = ncmds
        self.sizeofcmds = sizeofcmds

    # ---- load command 遍历 ----
    def commands(self):
        out, off = [], 32
        for _ in range(self.ncmds):
            cmd, cs = struct.unpack_from("<II", self.d, off)
            out.append((off, cmd, cs))
            off += cs
        return out

    def segments(self):
        segs = {}
        for off, cmd, cs in self.commands():
            if cmd != LC_SEGMENT_64:
                continue
            name = bytes(self.d[off + 8:off + 24]).split(b"\0")[0].decode()
            vmaddr, vmsize, fileoff, filesz = struct.unpack_from("<QQQQ", self.d, off + 24)
            nsects = struct.unpack_from("<I", self.d, off + 64)[0]
            segs[name] = dict(vmaddr=vmaddr, vmsize=vmsize, fileoff=fileoff,
                              filesz=filesz, nsects=nsects, off=off)
        return segs

    def first_section_offset(self):
        best = None
        for off, cmd, cs in self.commands():
            if cmd != LC_SEGMENT_64:
                continue
            nsects = struct.unpack_from("<I", self.d, off + 64)[0]
            for k in range(nsects):
                p = off + 72 + k * 80
                if p + 56 > len(self.d):
                    break
                size = struct.unpack_from("<Q", self.d, p + 40)[0]
                s_off = struct.unpack_from("<I", self.d, p + 48)[0]
                if s_off and size and (best is None or s_off < best):
                    best = s_off
        return best

    def vm_to_off(self, va):
        for name, s in self.segments().items():
            if s["vmaddr"] <= va < s["vmaddr"] + s["vmsize"]:
                if va - s["vmaddr"] < s["filesz"]:
                    return s["fileoff"] + (va - s["vmaddr"])
        return None

    # ---- L1a 摘除非法 load command ----
    def drop_bogus_commands(self):
        removed = []
        start = 32
        blocks = []
        for off, cmd, cs in self.commands():
            raw = bytes(self.d[off:off + cs])
            if cmd in (LC_VERSION_MIN_MACOSX, LC_UNKNOWN_0x29):
                removed.append((off, cmd, cs))
                continue
            blocks.append(raw)
        if not removed:
            return []
        blob = b"".join(blocks)
        self.d[start:start + len(blob)] = blob
        # 余下区域清零，避免残留旧命令字节
        tail = start + len(blob)
        end_old = start + self.sizeofcmds
        self.d[tail:end_old] = b"\0" * (end_old - tail)
        self.ncmds -= len(removed)
        self.sizeofcmds = len(blob)
        struct.pack_into("<II", self.d, 16, self.ncmds, self.sizeofcmds)
        return removed

    def verify_chain(self):
        off = 32
        for _ in range(self.ncmds):
            cmd, cs = struct.unpack_from("<II", self.d, off)
            if cs <= 0:
                raise SystemExit("load command 长度非法 @%#x" % off)
            off += cs
        if off != 32 + self.sizeofcmds:
            raise SystemExit("load command 链断裂: end=%#x expect=%#x"
                             % (off, 32 + self.sizeofcmds))
        return True

    def has_dylib(self, name):
        base = os.path.basename(name)
        for off, cmd, cs in self.commands():
            if cmd != LC_LOAD_DYLIB:
                continue
            nameoff = struct.unpack_from("<I", self.d, off + 8)[0]
            s = bytes(self.d[off + nameoff:off + cs]).split(b"\0")[0].decode("utf-8", "replace")
            if os.path.basename(s) == base:
                return True
        return False

    def add_load_dylib(self, path_str):
        blob = path_str.encode() + b"\0"
        hdr = 24
        cmdsize = align(hdr + len(blob), 8)
        cmd_blob = bytearray(cmdsize)
        struct.pack_into("<IIIIII", cmd_blob, 0,
                         LC_LOAD_DYLIB, cmdsize, hdr, 2, 0x10000, 0x10000)
        cmd_blob[hdr:hdr + len(blob)] = blob

        end_of_cmds = 32 + self.sizeofcmds
        first = self.first_section_offset() or end_of_cmds
        slack = first - end_of_cmds
        if slack < cmdsize:
            raise SystemExit("头部 slac不够: slack=%d need=%d" % (slack, cmdsize))
        self.d[end_of_cmds:end_of_cmds + cmdsize] = cmd_blob
        self.ncmds += 1
        self.sizeofcmds += cmdsize
        struct.pack_into("<II", self.d, 16, self.ncmds, self.sizeofcmds)
        return cmdsize, slack

    # ---- L2 AOB ----
    def find_unique(self, sig_hex):
        sig = bytes.fromhex(sig_hex)
        hits, i = [], 0
        while True:
            i = self.d.find(sig, i)
            if i < 0:
                break
            hits.append(i)
            if len(hits) > 8:
                break
            i += 1
        return hits

    def apply_aob(self, name, sig_hex, patches, dry=False):
        hits = self.find_unique(sig_hex)
        if len(hits) != 1:
            raise SystemExit("[%s] 签名命中 %d 处（要求恰好 1 处），版本可能变了"
                             % (name, len(hits)))
        base = hits[0]
        applied = []
        for inner, orig, new, note in patches:
            p = base + inner
            cur = struct.unpack_from("<I", self.d, p)[0]
            if cur != orig:
                raise SystemExit("[%s] @%#x 原字节 %08X != 期望 %08X (%s)"
                                 % (name, p, cur, orig, note))
            if not dry:
                struct.pack_into("<I", self.d, p, new)
            applied.append((p, orig, new, note))
        return base, applied


def codesign_entitlements(data):
    """读 LC_CODE_SIGNATURE 里的 entitlements，返回 key 列表（只用于报告）"""
    CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
    CSSLOT_ENTITLEMENTS = 5
    ncmds = struct.unpack_from("<I", data, 16)[0]
    off, sig = 32, None
    for _ in range(ncmds):
        cmd, cs = struct.unpack_from("<II", data, off)
        if cmd == LC_CODE_SIGNATURE:
            sig = struct.unpack_from("<II", data, off + 8)
        off += cs
    if not sig:
        return []
    do, ds = sig
    magic, length, count = struct.unpack_from(">III", data, do)
    if magic != CSMAGIC_EMBEDDED_SIGNATURE:
        return []
    keys = []
    for i in range(count):
        slot, boff = struct.unpack_from(">II", data, do + 12 + i * 8)
        if slot != CSSLOT_ENTITLEMENTS:
            continue
        bm, bl = struct.unpack_from(">II", data, do + boff)
        xml = data[do + boff + 8: do + boff + bl].decode("utf-8", "replace")
        for line in xml.splitlines():
            line = line.strip()
            if line.startswith("<key>"):
                keys.append(line.replace("<key>", "").replace("</key>", ""))
    return keys


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ipa", required=True)
    ap.add_argument("--dylib", default=None)
    ap.add_argument("--out", default=None)
    ap.add_argument("--exec-name", default="Vidora")
    ap.add_argument("--app-dir", default=APP_DIR)
    ap.add_argument("--no-aob", action="store_true", help="只做 load command + 注入")
    ap.add_argument("--no-dylib", action="store_true", help="只做 AOB，不注入 dylib")
    ap.add_argument("--verify-only", action="store_true")
    a = ap.parse_args()

    exe_path = "%s/%s" % (a.app_dir, a.exec_name)
    zin = zipfile.ZipFile(a.ipa)
    raw = zin.read(exe_path)
    print("二进制 %s : %d B" % (exe_path, len(raw)))
    print("md5      : %s" % hashlib.md5(raw).hexdigest())

    mo = MachO(raw)
    print("cpu      : %#x / %#x" % (mo.cputype & 0xFFFFFFFF, mo.cputype))
    print("ncmds    : %d  sizeofcmds=%#x" % (mo.ncmds, mo.sizeofcmds))
    print("entitlements(原签名) : %s" % ", ".join(codesign_entitlements(raw)) or "(none)")

    if a.verify_only:
        for name, sig, patches in AOB_PATCHES:
            hits = mo.find_unique(sig)
            state = "OK" if len(hits) == 1 else "MISS(%d)" % len(hits)
            print("  %-32s %s %s" % (name, state,
                                     hex(hits[0]) if len(hits) == 1 else ""))
        print("chain    : %s" % ("OK" if mo.verify_chain() else "BAD"))
        return

    if not a.out:
        raise SystemExit("需要 --out")

    # ---------- L1 ----------
    removed = mo.drop_bogus_commands()
    if removed:
        for off, cmd, cs in removed:
            print("[L1] 摘除非法 load command cmd=%#x @%#x (%d B)" % (cmd, off, cs))
    else:
        print("[L1] 未发现非法 load command，跳过")
    mo.verify_chain()
    print("[L1] ncmds=%d sizeofcmds=%#x 链完整" % (mo.ncmds, mo.sizeofcmds))

    # ---------- L2 ----------
    if not a.no_aob:
        for name, sig, patches in AOB_PATCHES:
            base, applied = mo.apply_aob(name, sig, patches)
            print("[L2] %-28s @%#x  %d 处" % (name, base, len(applied)))
            for p, o, n, note in applied:
                print("       %#x  %08X -> %08X  %s" % (p, o, n, note))
    else:
        print("[L2] 跳过 AOB（--no-aob）")

    # ---------- L3 ----------
    dylib_bytes = None
    if not a.no_dylib:
        if not a.dylib or not os.path.exists(a.dylib):
            raise SystemExit("需要 --dylib 且文件存在")
        dylib_bytes = open(a.dylib, "rb").read()
        dylib_name = os.path.basename(a.dylib)
        if not mo.has_dylib(dylib_name):
            added, slack = mo.add_load_dylib("@rpath/" + dylib_name)
            print("[L3] LC_LOAD_DYLIB @rpath/%s  +%d B (slack %d B)" %
                  (dylib_name, added, slack))
        else:
            print("[L3] LC_LOAD_DYLIB 已存在，跳过")
        mo.verify_chain()
    else:
        print("[L3] 跳过注入（--no-dylib）")

    patched = bytes(mo.d)

    # ---------- 打包 ----------
    zout = zipfile.ZipFile(a.out, "w", zipfile.ZIP_DEFLATED)
    n = 0
    for it in zin.infolist():
        if it.filename == exe_path:
            zout.writestr(it, patched)
        elif it.filename.startswith(a.app_dir + "/_CodeSignature/"):
            continue          # 旧签名作废，交给侧载工具重签
        else:
            zout.writestr(it, zin.read(it.filename))
        n += 1
    if dylib_bytes is not None:
        zout.writestr("%s/Frameworks/%s" % (a.app_dir, os.path.basename(a.dylib)),
                      dylib_bytes)
        n += 1
    zout.close()

    z = zipfile.ZipFile(a.out)
    print("\n输出 %s" % a.out)
    print("  条目 %d, %d B, zip %s" % (n, os.path.getsize(a.out),
                                       "OK" if z.testzip() is None else "BAD"))
    print("  主二进制 md5 %s" % hashlib.md5(patched).hexdigest())


if __name__ == "__main__":
    main()
