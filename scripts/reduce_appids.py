#!/usr/bin/env python3
"""
reduce_appids.py — 给 atvloadly 侧载前「省 App ID」

背景：免费 Apple Developer 账号有硬限制
    You may create up to 10 App IDs every 7 days.   (error 9120)

而 Vidora 1.0.7 里带一个 TV Top Shelf 扩展：
    Payload/Vidora.app/PlugIns/VidoraTS.appex     (com.apple.tv-top-shelf)
签名时它需要**独立的 App ID**，所以「装一次 = 消耗 2 个额度」。

Top Shelf 只是 Apple TV 主屏顶部的推荐位，侧载场景完全不需要。
删掉它 → 装一次只消耗 1 个额度，且不影响启动 / 播放 / 会员。

另外提供 --bundle-id：把主包改成一个**你账号里已存在**的 App ID，
atvloadly 检测到已存在就不会再调 addAppId.action，彻底绕开配额。

用法：
  # 只删 Top Shelf 扩展（推荐先做这个）
  python reduce_appids.py --ipa in.ipa --out out.ipa --strip-plugins

  # 删扩展 + 改 bundle id 复用已有 App ID
  python reduce_appids.py --ipa in.ipa --out out.ipa \
      --strip-plugins --bundle-id com.snowlee.eplayerx

  # 只看看会干什么
  python reduce_appids.py --ipa in.ipa --dry-run
"""
import argparse
import os
import plistlib
import shutil
import sys
import zipfile

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

# 侧载不需要、且会额外吃 App ID 的扩展类型
DROPPABLE_EXT_POINTS = {
    "com.apple.tv-top-shelf",                       # tvOS 主屏推荐位
    "com.apple.widgetkit-extension",                # 小组件
    "com.apple.intents-service",                    # Siri/快捷指令
    "com.apple.intents-ui-service",
    "com.apple.share-services",                     # 分享扩展
    "com.apple.photo-editing",
    "com.apple.quicklook.preview",
    "com.apple.FileProvider",
    "com.apple.Safari.shared-links-extension",
}


def load_plist(z, path):
    try:
        return plistlib.loads(z.read(path))
    except Exception:
        return None


def ext_point(d):
    if not isinstance(d, dict):
        return None
    ext = d.get("NSExtension")
    if not isinstance(ext, dict):
        return None
    return ext.get("NSExtensionPointIdentifier")


def discover(z):
    """返回 (主包目录, 主 Info.plist 路径, [appex 目录列表])"""
    apps = set()
    for n in z.namelist():
        if n.startswith("Payload/") and n.count("/") >= 2 and n.endswith(".app/"):
            apps.add(n)
    apps = sorted(apps, key=len)
    if not apps:
        raise SystemExit("找不到 Payload/*.app")
    main = apps[0]
    plugins = []
    for n in z.namelist():
        if n.startswith(main + "PlugIns/") and n.endswith(".appex/"):
            plugins.append(n)
    return main, main + "Info.plist", plugins


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ipa", required=True)
    ap.add_argument("--out")
    ap.add_argument("--strip-plugins", action="store_true",
                    help="删掉侧载不需要的扩展（省 App ID）")
    ap.add_argument("--keep-plugin", action="append", default=[],
                    help="保留指定扩展目录名（可多次）")
    ap.add_argument("--bundle-id", default=None,
                    help="把主包 CFBundleIdentifier 改成这个（须为已存在的 App ID）")
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args()

    z = zipfile.ZipFile(a.ipa)
    main_app, main_plist, plugins = discover(z)
    main_info = load_plist(z, main_plist) or {}
    cur_bid = main_info.get("CFBundleIdentifier")

    print("主包      : %s" % main_app)
    print("bundle id : %s" % cur_bid)

    print("\n扩展 %d 个：" % len(plugins))
    drop = []
    for p in plugins:
        info = load_plist(z, p + "Info.plist") or {}
        point = ext_point(info)
        name = p.rstrip("/").split("/")[-1]
        keep = name in a.keep_plugin
        needless = point in DROPPABLE_EXT_POINTS
        if a.strip_plugins and needless and not keep:
            drop.append(p)
            print("  %-22s %-34s -> 删除（省 1 个 App ID）" % (name, point))
        else:
            print("  %-22s %-34s -> 保留%s" % (
                name, point, "（显式保留）" if keep else ""))

    need = 1 + (len(plugins) - len(drop))
    print("\n签名需要 App ID 数：原 %d -> 现 %d" % (1 + len(plugins), need))

    if a.bundle_id and a.bundle_id != cur_bid:
        print("bundle id 改写：%s -> %s" % (cur_bid, a.bundle_id))
        print("  注意：App Group / iCloud / URL scheme 会随之失效，")
        print("        Vidora 侧已由 App Group 重定向补丁 + CloudKit .none 兜住。")

    if a.dry_run:
        print("\n(dry-run，未写文件)")
        return
    if not a.out:
        raise SystemExit("需要 --out")

    drop_set = set(drop)
    zout = zipfile.ZipFile(a.out, "w", zipfile.ZIP_DEFLATED)
    n = 0
    for it in z.infolist():
        name = it.filename
        # 顶层 _CodeSignature 永远作废
        if name.startswith(main_app + "_CodeSignature/"):
            continue
        # 被删扩展的整个目录
        if any(name.startswith(d) or name == d[:-1] for d in drop_set):
            continue
        data = z.read(name)
        if name == main_plist:
            info = plistlib.loads(data)
            if a.bundle_id:
                info["CFBundleIdentifier"] = a.bundle_id
            # URL scheme 里如果嵌了旧 id，一并改掉（不改也行，改了更干净）
            if a.bundle_id:
                urls = info.get("CFBundleURLTypes") or []
                for u in urls:
                    if u.get("CFBundleURLName") == cur_bid:
                        u["CFBundleURLName"] = a.bundle_id
                info["CFBundleURLTypes"] = urls
            data = plistlib.dumps(info)
        zout.writestr(it, data)
        n += 1
    zout.close()

    zz = zipfile.ZipFile(a.out)
    print("\n输出 %s" % a.out)
    print("  条目 %d（原 %d），%d B，zip %s" % (
        n, len(z.infolist()), os.path.getsize(a.out),
        "OK" if zz.testzip() is None else "BAD"))
    left = [x for x in zz.namelist() if x.endswith(".appex/")]
    print("  剩余扩展：%s" % (left if left else "无"))


if __name__ == "__main__":
    main()
