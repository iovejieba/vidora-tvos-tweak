# VidoraBypass 静态库 · 接入说明（给主工程用）

## 1. 拿到库

CI 每次 push 都会产出 `libVidoraBypass.a`，从 Actions 页面 artifact 下载即可。

或本地/自建构建：

```bash
ZIG=/path/to/zig SDK=/path/to/AppleTVOS12.4.sdk bash scripts/build_static.sh
python scripts/verify_lib.py build/lib/libVidoraBypass.a
```

## 2. 接入主工程

### 2.1 放文件

```
YourApp/
├── Vendor/
│   ├── libVidoraBypass.a
│   └── VidoraBypass.h
```

### 2.2 链接设置（Xcode）

```
Other Linker Flags  += -ObjC  -lVidoraBypass
Library Search Paths += $(PROJECT_DIR)/YourApp/Vendor
Header Search Paths  += $(PROJECT_DIR)/YourApp/Vendor
```

### 2.3 调用时机

```objc
#import "VidoraBypass.h"

- (BOOL)application:(UIApplication *)app
    didFinishLaunchingWithOptions:(NSDictionary *)opts {
    int n = vb_install();          // 幂等，重复调用无害
    NSLog(@"[boot] vidora bypass version=%#x hooks=%d", vb_version(), n);
    // ...
    return YES;
}
```

Swift 主工程：

```swift
@_silgen_name("vb_install") func vb_install() -> Int32
@_silgen_name("vb_version") func vb_version() -> Int32

func application(_ app: UIApplication,
                 didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    let n = vb_install()
    NSLog("[boot] vidora bypass hooks=\(n)")
    return true
}
```

## 3. 它会做什么

| 目标 | 做法 |
|---|---|
| `-[NSFileManager containerURLForSecurityApplicationGroupIdentifier:]` | 指到 `<sandbox>/Library/Application Support/ApplicationGroupContainers/<group>`，并逐级建好 `Library`、`Library/Application Support`、`Caches`、`Preferences` |
| `-[NSUserDefaults* objectForKey: / boolForKey: / integerForKey:]` | 键名含 `pro`/`vip`/`entitle`/`lifetime`/`member`/`purchased`/`unlock` → 返回真；其余**原样回落** |

类簇（`NSUserDefaults` 的真身是私有子类）靠 `objc_getClassList` 分块枚举 + 父类链匹配，
不写死类名，版本升级改内部类名不影响。

## 4. 它**不**做什么（重要）

这个静态库是**容器层兜底**，不是会员判定的主体。

Vidora 的会员状态在 `Vidora/SubscriptionManager.swift`：

```
hasPro()          = identityIsReady && !needsReconciliation
                    && ( RevenueCat RCCustomerInfo.entitlements["vidora_pro"] 已激活
                         || 本地购买台账 _localPurchases 非空 )
needsPaywall()    = !hasPro && tier >= 2
tier(productID)   = 月 1 / 年 2 / 永久 3
```

Pro 状态**不是** UserDefaults 键，所以光靠这个静态库不会解锁会员。
会员判定要走 IPA 侧的 AOB 补丁（`scripts/patch_vidora.py` 的 L2 六处），
两者叠加才是完整方案：

```
L1  load command 清理            ← patch_vidora.py
L2  AOB 补丁（启动 + 会员）       ← patch_vidora.py
L3  App Group / UserDefaults 兜底 ← 本静态库
```

## 5. 排查

启动后看日志：

```
[VidoraBypass] hooked -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:]
[VidoraBypass] install done
```

没有这两行 → 静态库没被链进来。三种常见原因：

1. 漏了 `-ObjC`（静态库里的纯 C 符号其实能拉到，但同一库以后加分类就会丢）
2. `Library Search Paths` 没指到 `Vendor/`
3. 库文件名不是 `libVidoraBypass.a`（`-l` 前缀必须是 `lib`）

容器路径验证：App 沙盒里应出现

```
Library/Application Support/ApplicationGroupContainers/group.date.wwmm.vidora/
```

如果 SwiftData 还是报 `Could not create ModelContainer`，说明崩点不在容器层，
回去看 `patch_vidora.py` 的 L2 前两处（`CloudKitDatabase.automatic` → `.none`）有没有打上。
