#!/usr/bin/env python3
"""
check_hooks.py — 离线校验 dylib 的 hook 目标在目标二进制里真实存在

不需要 IDA：只扫 Mach-O 的字符串区，确认
  · selector 名出现在 __objc_methname / __cstring
  · 涉及的 ObjC 类名出现在 __objc_classname
  · 补丁点 AOB 唯一命中

用法：
  python check_hooks.py --ipa "Vidora (tvOS)_1.0.7.ipa"
"""
import argparse
import struct
import sys
import zipfile

REQUIRED_SELECTORS = [
    "containerURLForSecurityApplicationGroupIdentifier:",
    "defaultContainer",
    "objectForKey:",
    "boolForKey:",
    "integerForKey:",
    "stringForKey:",
]

# 可选 selector：存在才 hook，不存在不算失败
OPTIONAL_SELECTORS = [
    "containerWithIdentifier:",
]

REQUIRED_CLASSES = [
    "NSFileManager",
    "CKContainer",
    "NSUserDefaults",
]

# 判定链里出现的“家族键”证据：类/文件/字段名
#   注意 vidora_pro 是 Swift 内联小字符串（movz 立即数拼装），
#   二进制里没有字面量，不要拿它当证据。
REQUIRED_MARKERS = [
    "SubscriptionManager",
    "RCCustomerInfo",
    "local_purchase_evaluated",
]

AOB = [
    ("CloudKitDatabase.automatic #1",
     "c00280d20000faf2bf307a94e80317aac9307a94a8477a94b40354f8e80314aa"),
    ("CloudKitDatabase.automatic #2",
     "a82300d1150110f8b40353f8e80314aa8c307a94e80318aa81307a94a84300d1"),
    ("hasPro",
     "ff4301d1f85f01a9f65702a9f44f03a9fd7b04a9fd030191"
     "f30314aa609800d0004015913cf24994f60300aa28d400b0"),
    ("needsPaywall",
     "ff4302d1fc6f03a9fa6704a9f85f05a9f65706a9f44f07a9"
     "fd7b08a9fd030291f50314aabc110094c00f00b4f90300aa"),
    ("localTier",
     "ff0303d1fc6f06a9fa6707a9f85f08a9f65709a9f44f0aa9"
     "fd7b0ba9fdc30291ca160094e00700f9200100b4e02f00f9"),
    ("tierOf",
     "f657bda9f44f01a9fd7b02a9fd830091f30301aaf40300aa"
     "350380d21500faf288aa009008411591088100d1010141b2"),
]


def count(data, needle):
    n, i = 0, 0
    while True:
        i = data.find(needle, i)
        if i < 0:
            return n
        n += 1
        i += 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ipa", required=True)
    ap.add_argument("--exec-name", default="Vidora")
    ap.add_argument("--app-dir", default="Payload/Vidora.app")
    a = ap.parse_args()

    z = zipfile.ZipFile(a.ipa)
    data = z.read("%s/%s" % (a.app_dir, a.exec_name))
    print("binary %d B" % len(data))
    ok = True

    print("\n== selectors")
    for s in REQUIRED_SELECTORS:
        n = count(data, s.encode() + b"\0")
        print("  %-56s %s (%d)" % (s, "OK" if n else "MISS", n))
        ok &= n > 0

    print("\n== selectors (optional)")
    for s in OPTIONAL_SELECTORS:
        n = count(data, s.encode() + b"\0")
        print("  %-56s %s (%d)" % (s, "OK" if n else "absent", n))

    print("\n== classes")
    for s in REQUIRED_CLASSES:
        n = count(data, s.encode())
        print("  %-56s %s (%d)" % (s, "OK" if n else "MISS", n))
        ok &= n > 0

    print("\n== judging-chain markers")
    for s in REQUIRED_MARKERS:
        n = count(data, s.encode())
        print("  %-56s %s (%d)" % (s, "OK" if n else "MISS", n))
        ok &= n > 0

    print("\n== AOB")
    for name, sig in AOB:
        hits, i = [], 0
        b = bytes.fromhex(sig)
        while True:
            i = data.find(b, i)
            if i < 0:
                break
            hits.append(i)
            i += 1
        good = len(hits) == 1
        print("  %-32s %s %s" % (name, "UNIQUE" if good else "COUNT=%d" % len(hits),
                                 hex(hits[0]) if hits else ""))
        ok &= good

    print("\nRESULT: %s" % ("ALL OK" if ok else "HAS MISSES"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
