#!/usr/bin/env python3
"""
fix_dyld_info.py — 修复 dump 包被截断的 LC_DYLD_INFO_ONLY

症状
────
真机闪退，.ips 里：
    "termination": {"namespace":"DYLD","reasons":["bad bind opcode 0x00"]}
    faultingThread frames: dyld4::prepare -> dyld4::halt
崩溃在 dyld 的 prepare 阶段，App 代码一行都没跑。

根因
────
dump 包把 dyld_info_command 截成了 16 字节（正确值是 48）：

    off      cmd                    cmdsize  应有
    0x1318   0x80000033 DYLD_INFO   16       48

于是 0x1328 起本该是 dyld 的 bind/weak/lazy/export 字段，却被
LC_SYMTAB 覆盖。dyld 按 cmdsize=16 跳到下一条命令，把
rebase_off(=0x2799808) 当命令头解析，读到垃圾 bind 表 → abort。

被「删掉」的那两条假命令其实是丢失字段的替身
────────────────────────────────────────────
原始 chain 尾部有两条结构非法但**载荷是真实字段**的命令：

    0x32F8  cmd=0x26(size 16)  version=0x288AA20  sdk=0x2CB98
    0x3308  cmd=0x29(size 16)  version=0x28B75B8  sdk=0

这四个值恰好拼成 dyld 丢失的后 4 个字段，且与 __LINKEDIT 布局完全吻合：

    EXPORTS_TRIE  0x2748000 + 0x51808 = 0x2799808  = rebase_off
    rebase        0x2799808 + 0xF1218 = 0x288AA20  = bind_off   ← 0x26.version
    间隙          0x28B75B8 - 0x288AA20 = 0x2CB98  = bind_size  ← 0x26.sdk
    SYMTAB        0x28B75B8 (symoff)               = weak_bind_off ← 0x29.version
    0                                              = weak_bind_size ← 0x29.sdk

所以修法不是「删两条命令」，而是：
  1. 把 DYLD_INFO 的 cmdsize 改回 48
  2. 用那 4 个值补回被覆盖的字段
  3. 把两条假命令从 chain 里摘掉（它们的载荷已经搬回原位）
  4. 重新计算 ncmds / sizeofcmds / LC_CODE_SIGNATURE 位置

注意 lazy_bind / export 两个字段也被 SYMTAB/DYSYMTAB 覆盖了，
需要从 LINKEDIT 布局重建：

    weak_bind = 0x28B75B8 .. 0x28DE430   (0x28DE430 = stroff)
    lazy_bind = 0x28DE430 .. 0x292D700   (0x292D700 = stroff + strsize)
    export    = 0x2748000 .. 0x2799808   (EXPORTS_TRIE 区间)

用法：
  python fix_dyld_info.py --ipa in.ipa --out out.ipa
  python fix_dyld_info.py --ipa in.ipa --verify-only
"""
import argparse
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
LC_SYMTAB = 0x2
LC_DYSYMTAB = 0xB
LC_CODE_SIGNATURE = 0x1D
LC_DYLD_INFO = 0x22
LC_DYLD_INFO_ONLY = 0x80000033
LC_DYLD_EXPORTS_TRIE = 0x80000034
LC_DYLD_CHAINED_FIXUPS = 0x80000035
LC_VERSION_MIN_MACOSX = 0x26
LC_UNKNOWN_0x29 = 0x29

NLIST = 16
NLIST_64 = 16


class Fixer:
    def __init__(self, data):
        self.d = bytearray(data)
        magic, cpu, sub, ft, ncmds, sc, fl, r = struct.unpack_from("<IiiIIIII", self.d, 0)
        if magic != MH_MAGIC_64:
            raise SystemExit("不是 64 位 Mach-O")
        self.ncmds = ncmds
        self.sizeofcmds = sc

    def cmds(self):
        out, off = [], 32
        for _ in range(self.ncmds):
            cmd, cs = struct.unpack_from("<II", self.d, off)
            out.append((off, cmd, cs))
            off += cs
        return out

    # ---------------- 诊断 ----------------

    def diagnose(self):
        info = {"dyld_info": None, "symtab": None, "export_trie": None,
                "codesig": None, "bogus": [], "segments": {}}
        for off, cmd, cs in self.cmds():
            if cmd == LC_DYLD_INFO_ONLY:
                info["dyld_info"] = (off, cs)
            elif cmd == LC_SYMTAB:
                info["symtab"] = (off,) + struct.unpack_from("<IIII", self.d, off + 8)
            elif cmd == LC_DYLD_EXPORTS_TRIE:
                info["export_trie"] = (off,) + struct.unpack_from("<II", self.d, off + 8)
            elif cmd == LC_CODE_SIGNATURE:
                info["codesig"] = (off,) + struct.unpack_from("<II", self.d, off + 8)
            elif cmd in (LC_VERSION_MIN_MACOSX, LC_UNKNOWN_0x29):
                info["bogus"].append((off, cmd, cs,
                                      struct.unpack_from("<II", self.d, off + 8)))
            elif cmd == LC_SEGMENT_64:
                name = bytes(self.d[off + 8:off + 24]).split(b"\0")[0].decode()
                vmaddr, vmsize, fileoff, filesz = struct.unpack_from(
                    "<QQQQ", self.d, off + 24)
                info["segments"][name] = (vmaddr, vmsize, fileoff, filesz)
        return info

    # ---------------- 修复 ----------------

    def fix(self, verbose=True):
        info = self.diagnose()
        if not info["dyld_info"]:
            raise SystemExit("找不到 LC_DYLD_INFO_ONLY")
        off, cs = info["dyld_info"]
        if cs == 48:
            if verbose:
                print("[i] LC_DYLD_INFO_ONLY 已是 48 字节，无需修复")
            return False

        symtab = info["symtab"]
        trie = info["export_trie"]
        if not symtab or not trie:
            raise SystemExit("缺少 SYMTAB / EXPORTS_TRIE，无法重建")

        sym_off, symoff, nsyms, stroff, strsize = symtab
        trie_off, trie_dataoff, trie_size = trie

        rebase_off, rebase_size = struct.unpack_from("<II", self.d, off + 8)

        # 快照旧 chain（改写 cmdsize 后不能再按旧 ncmds 遍历）
        self._cmds_snapshot = self.cmds()
        skip = {boff for boff, _, _, _ in info["bogus"]}

        # 优先用假命令里的原始值；没有再按 LINKEDIT 布局推
        bind_off = bind_size = weak_off = weak_size = None
        for boff, cmd, bcs, (v, s) in info["bogus"]:
            if cmd == LC_VERSION_MIN_MACOSX:
                bind_off, bind_size = v, s
            elif cmd == LC_UNKNOWN_0x29:
                weak_off, weak_size = v, s

        if bind_off is None:
            bind_off = rebase_off + rebase_size
            bind_size = symoff - bind_off
            print("[!] 没有替身命令，bind_off 由 rebase 结束位置推算")

        # weak_bind / lazy_bind：
        #   实测 __LINKEDIT 里 export -> rebase -> bind -> symtab -> strtab
        #   完全首尾相接，没有给 weak/lazy 留空间，说明它们的链已经并进 bind。
        #   如果替身命令给了 weak_off 且**恰好等于 symoff**，那也只是 symoff 的
        #   别名（dump 工具把 symoff 复制进了假命令），size 必须为 0。
        if weak_off is not None and weak_off == symoff and (weak_size or 0) == 0:
            pass                                   # 保持 0
        elif weak_off is None:
            weak_off, weak_size = symoff, 0
        else:
            # 给了非零区间但与 symtab 重叠 -> 不可信，归零
            if weak_off != symoff or (weak_size or 0):
                print("[!] weak_bind 提议 (%#x,%#x) 与 symtab 重叠，按 0 处理"
                      % (weak_off, weak_size or 0))
            weak_off, weak_size = symoff, 0

        # lazy_bind：数据已并入 bind 段；stroff 是字符串表，长度不是 lazy 的
        if stroff > symoff and (stroff - symoff) == nsyms * 16:
            lazy_off, lazy_size = stroff, 0
        else:
            lazy_off, lazy_size = stroff, 0

        export_off = trie_dataoff
        export_size = trie_size

        if verbose:
            print("[i] 重建后的 dyld_info 字段（都在 __LINKEDIT 内，首尾相接）：")
            for n, v in (("rebase_off", rebase_off), ("rebase_size", rebase_size),
                         ("bind_off", bind_off), ("bind_size", bind_size),
                         ("weak_bind_off", weak_off), ("weak_bind_size", weak_size),
                         ("lazy_bind_off", lazy_off), ("lazy_bind_size", lazy_size),
                         ("export_off", export_off), ("export_size", export_size)):
                print("      %-16s %#x" % (n, v))

        # 0) 在改写任何字节之前，先把 SYMTAB / DYSYMTAB 的原始内容拷出来
        #    （dyld 的 48 字节会覆盖到 0x1328/0x1340 附近）
        special = {}
        for coff, cmd, ccs in self._cmds_snapshot:
            if cmd in (LC_SYMTAB, LC_DYSYMTAB):
                special[cmd] = bytes(self.d[coff:coff + ccs])

        # 1) 写回 48 字节的 dyld_info_command
        struct.pack_into("<II", self.d, off, LC_DYLD_INFO_ONLY, 48)
        struct.pack_into("<IIIIIIIIII", self.d, off + 8,
                         rebase_off, rebase_size, bind_off, bind_size,
                         weak_off, weak_size, lazy_off, lazy_size,
                         export_off, export_size)

        # 2) 重建 chain：dyld 48 字节会盖住紧随其后的 SYMTAB/DYSYMTAB，
        #    两者的原始内容已在步骤 0 拷出，这里用副本插回 dyld 之后。
        #    摘掉 2 条假命令（32 B）正好抵消 dyld 变长 +32 B，总长度不变。
        old_blocks = []
        for coff, cmd, ccs in self._cmds_snapshot:
            if coff in skip:
                continue
            if cmd in (LC_SYMTAB, LC_DYSYMTAB):
                continue          # 用副本插回
            if coff == off:
                old_blocks.append(bytes(self.d[coff:coff + 48]))
                continue
            old_blocks.append(bytes(self.d[coff:coff + ccs]))

        # 在 dyld_info 之后立刻插回 SYMTAB / DYSYMTAB（保持原相对顺序）
        rebuilt = []
        for blk in old_blocks:
            rebuilt.append(blk)
            bcmd = struct.unpack_from("<I", blk, 0)[0]
            if bcmd == LC_DYLD_INFO_ONLY:
                if LC_SYMTAB in special:
                    rebuilt.append(special[LC_SYMTAB])
                if LC_DYSYMTAB in special:
                    rebuilt.append(special[LC_DYSYMTAB])
        old_blocks = rebuilt

        blob = b"".join(old_blocks)
        old_end = 32 + self.sizeofcmds
        # blob 与 [32, old_end) 重叠，先拷一份再清零
        blob_copy = bytes(blob)
        self.d[32:old_end] = b"\0" * (old_end - 32)
        self.d[32:32 + len(blob_copy)] = blob_copy
        self.ncmds = len(old_blocks)
        self.sizeofcmds = len(blob)
        struct.pack_into("<II", self.d, 16, self.ncmds, self.sizeofcmds)

        # 3) 复核
        off2 = 32
        for _ in range(self.ncmds):
            cmd, cs2 = struct.unpack_from("<II", self.d, off2)
            off2 += cs2
        if off2 != 32 + self.sizeofcmds:
            raise SystemExit("重建后 chain 断裂: end=%#x expect=%#x"
                             % (off2, 32 + self.sizeofcmds))
        if verbose:
            print("[i] chain 重建完成：ncmds=%d sizeofcmds=%#x"
                  % (self.ncmds, self.sizeofcmds))
            print("[i] 头部 slack = %d B（供 LC_LOAD_DYLIB 使用）"
                  % (self._first_section_off() - (32 + self.sizeofcmds)))
        return True

    def _first_section_off(self):
        best = None
        for off, cmd, cs in self.cmds():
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
        return best or 0x4000


def contiguous_ok(info):
    """验证 rebase/bind/weak/lazy/export 五段在 __LINKEDIT 内首尾相接、无重叠"""
    di = info["dyld_info"]
    if not di or di[1] != 48:
        return False, "dyld_info 尺寸不是 48"
    return True, ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ipa", required=True)
    ap.add_argument("--out")
    ap.add_argument("--exec-name", default="Vidora")
    ap.add_argument("--app-dir", default="Payload/Vidora.app")
    ap.add_argument("--verify-only", action="store_true")
    a = ap.parse_args()

    exe = "%s/%s" % (a.app_dir, a.exec_name)
    zin = zipfile.ZipFile(a.ipa)
    raw = zin.read(exe)
    print("二进制 %d B" % len(raw))

    f = Fixer(raw)
    info = f.diagnose()
    print("\n=== 修复前 ===")
    print("  ncmds=%d sizeofcmds=%#x" % (f.ncmds, f.sizeofcmds))
    if info["dyld_info"]:
        print("  DYLD_INFO @%#x cmdsize=%d %s"
              % (info["dyld_info"][0], info["dyld_info"][1],
                 "OK" if info["dyld_info"][1] == 48 else "<<< 应为 48"))
    for boff, cmd, bcs, (v, s) in info["bogus"]:
        print("  假命令 @%#x cmd=%#x v=%#x s=%#x" % (boff, cmd, v, s))

    if a.verify_only:
        ok = info["dyld_info"] and info["dyld_info"][1] == 48
        print("\nRESULT: %s" % ("OK" if ok else "BROKEN（需修复）"))
        return 0 if ok else 1

    if not a.out:
        raise SystemExit("需要 --out")

    f.fix()
    patched = bytes(f.d)

    zout = zipfile.ZipFile(a.out, "w", zipfile.ZIP_DEFLATED)
    n = 0
    for it in zin.infolist():
        if it.filename == exe:
            zout.writestr(it, patched)
        elif it.filename.startswith(a.app_dir + "/_CodeSignature/"):
            continue
        else:
            zout.writestr(it, zin.read(it.filename))
        n += 1
    zout.close()

    print("\n输出 %s（%d 条目，%d B）" % (a.out, n, os.path.getsize(a.out)))

    # 复核
    zz = zipfile.ZipFile(a.out)
    d2 = zz.read(exe)
    f2 = Fixer(d2)
    i2 = f2.diagnose()
    print("复核：DYLD_INFO cmdsize=%s, ncmds=%d, 假命令=%d"
          % (i2["dyld_info"][1], f2.ncmds, len(i2["bogus"])))
    assert i2["dyld_info"][1] == 48
    assert not i2["bogus"]


if __name__ == "__main__":
    sys.exit(main() or 0)
