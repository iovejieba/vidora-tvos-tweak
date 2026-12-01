# Vidora tvOS SDK / 侧载补丁 · 交叉编译

免费 GitHub 账号跑不了 `macos-*` runner（秒取消，`steps: 0`），所以整套东西在
`ubuntu-latest` 上用 zig 交叉编译。

## 内容

| 路径 | 作用 |
|---|---|
| `src/VidoraBypass.c` | 纯 C 单文件补丁：App Group 容器重定向 + UserDefaults 家族键通配 |
| `include/VidoraBypass.h` | 对外只有 `vb_install()` / `vb_version()` |
| `scripts/build_static.sh` | 交叉编译 → `libVidoraBypass.a` |
| `scripts/verify_lib.py` | 离线校验归档结构、platform、导出符号、依赖洁净度 |
| `scripts/patch_vidora.py` | IPA 侧：清 load command + AOB 补丁 + 注入 dylib |
| `scripts/check_hooks.py` | 离线核对 hook 目标在目标二进制里是否真实存在 |
| `docs/INTEGRATION.md` | 给主工程的接入说明（Xcode 设置、Swift/ObjC 调用、排查） |

## CI 状态

`ubuntu-latest` + zig 0.13 交叉编译，已跑通：

```
Run build / static-lib  ->  success
artifact: libVidoraBypass.a (24696 B)
  member VidoraBypass.o   cpu=0x100000c sub=0x0 platform=3 size=24488
  symbol vb_install       OK
  symbol vb_version       OK
RESULT: ALL OK
```

> 第一次跑挂在「ObjC 源编译校验」那步：漏了 `-F"$SDK/System/Library/Frameworks"`，
> `Foundation/Foundation.h` 找不到。已修（commit `74f16e6`）。

## zig 的两个坑（这仓库的全部意义）

1. **target 写法**
   - `arm64e-apple-tvos15.0` → `UnknownArchitecture`
   - `aarch64-apple-tvos` / `aarch64-apple-tvos.15.0` → `UnknownOperatingSystem`
   - `aarch64-tvos.15.0` → **编译能过**

2. **静态库反而绕开了链接坑**
   `zig cc -dynamiclib` 会去找 libSystem，报
   ```
   error: unable to find libSystem system library
   ```
   zig 自带 `lib/libc/darwin/libSystem.tbd` 只声明 `macos/maccatalyst`；
   换 theos SDK 的 `libSystem.B.tbd`（`platform: tvos`）也不行，它不支持在
   tvos 上解析该 tbd 的 `reexported-libraries`。

   **静态库不链接**，所以 `zig cc -c` + `zig ar` 直接产出，无需处理 libSystem。
   这也正是选静态库路线而不是 dylib 路线的实际理由。

## 用法

```bash
# 本地/CI：产出静态库
ZIG=/path/to/zig SDK=/path/to/AppleTVOS12.4.sdk bash scripts/build_static.sh
python scripts/verify_lib.py build/libVidoraBypass.a

# IPA 侧
python scripts/patch_vidora.py --ipa "Vidora (tvOS)_1.0.7.ipa" --verify-only
python scripts/patch_vidora.py --ipa <ipa> --dylib <dylib> --out out.ipa
```

## 目标工程侧接入

```objc
extern int vb_install(void);

- (BOOL)application:(UIApplication *)app
    didFinishLaunchingWithOptions:(NSDictionary *)opts {
    vb_install();      // 幂等，调多次无害
    return YES;
}
```

链接期需要把 `libVidoraBypass.a` 放进 `OTHER_LDFLAGS`，并加 `-ObjC`
（`vb_install` 是 C 符号，正常引用即可；`-ObjC` 是为了同一静态库里
将来的 ObjC 分类不被剥掉）。

## 产物校验（已实测）

```
archive: build/libVidoraBypass.a (24584 B)
  member VidoraBypass.o   cpu=0x100000c sub=0x0 platform=3 size=24376
  symbol vb_install       OK
  symbol vb_version       OK
RESULT: ALL OK
```

`platform=3` 是 tvOS；`sub=0x0` 是 arm64（可链接进 arm64e 主二进制）。

## 免费账号 App ID 配额（error 9120）

```
Your maximum App ID limit has been reached.
You may create up to 10 App IDs every 7 days.
```

这是 **Apple 侧硬限制**，不是签名工具的问题。atvloadly / Sideloadly / AltStore 都一样，
它们遇到不存在的 App ID 就会调 `addAppId.action`，10 个用完就卡死。

**Vidora 会吃两个额度**：主包 + `VidoraTS.appex`（`com.apple.tv-top-shelf`）。

### 两条解法

`scripts/reduce_appids.py`：

```bash
# ① 删掉 Top Shelf 扩展：2 个额度 -> 1 个额度
python scripts/reduce_appids.py --ipa in.ipa --out out.ipa --strip-plugins

# ② 再把 bundle id 改成一个你账号里已存在的 App ID：
#    已存在就不会再 addAppId，彻底绕开配额
python scripts/reduce_appids.py --ipa in.ipa --out out.ipa     --strip-plugins --bundle-id com.snowlee.eplayerx
```

Top Shelf 只是 Apple TV 主屏顶部推荐位，删掉不影响启动 / 播放 / 会员。

> bundle id 改写后 `documents` 里的旧数据路径会变（App 视为新应用），
> 但 Vidora 的 App Group 已经由补丁重定向到沙盒内，CloudKit 也已 `.none`，不受影响。
> 剩下的旧 id 只有遥测/日志标签和 StoreKit 产品 ID —— 产品 ID 由

`localTier` / `tierOf` 补丁常量兜住，不依赖真实购买。

### 配额怎么等

7 天滚动窗口。想立刻知道哪天恢复，去
[developer.apple.com/account/resources/identifiers](https://developer.apple.com/account/resources/identifiers/list)
数一下现有 App ID，超过 10 天前的那些会自动释放额度。
