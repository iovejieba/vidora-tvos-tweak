//
//  VidoraBypass.mm — Vidora (tvOS) 自签侧载补丁 dylib
//
//  设计原则：**不写硬编码偏移，不猜 Swift 类名**
//    1. 只用公开 ObjC API 的 selector / 运行时类表匹配
//    2. 类名只按「家族关键字」模糊命中，版本改名不影响
//    3. 方法替换幂等（先 class_addMethod，失败再 setImplementation），
//       避免 method_exchangeImplementations 在多类复用同一 IMP 时互相抵消
//    4. 所有 hook 都保存原 IMP，逐调用回落，绝不整段吃掉原实现
//
//  编译：clang -target arm64e-apple-tvos15.0 -dynamiclib -fobjc-arc
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <string.h>
#import <stdlib.h>
#import <dispatch/dispatch.h>

#define VB_LOG(fmt, ...) NSLog(@"[VidoraBypass] " fmt, ##__VA_ARGS__)

// ===========================================================================
// 0. 通用工具
// ===========================================================================

static BOOL VBReplace(Class cls, SEL sel, IMP imp, const char *types) {
    if (!cls || !sel || !imp) return NO;
    Method own = class_getInstanceMethod(cls, sel);
    if (!own) return NO;
    if (method_getImplementation(own) == imp) return YES;
    if (class_addMethod(cls, sel, imp, types)) return YES;
    own = class_getInstanceMethod(cls, sel);
    if (!own) return NO;
    method_setImplementation(own, imp);
    return YES;
}

static BOOL VBReplaceMeta(Class cls, SEL sel, IMP imp, const char *types) {
    if (!cls || !sel || !imp) return NO;
    Class meta = object_getClass(cls);
    Method m = class_getClassMethod(cls, sel);
    if (!m) return NO;
    if (method_getImplementation(m) == imp) return YES;
    if (class_addMethod(meta, sel, imp, types)) return YES;
    m = class_getClassMethod(cls, sel);
    if (!m) return NO;
    method_setImplementation(m, imp);
    return YES;
}

static BOOL VBNameHasAny(const char *name, const char *const *keys, size_t n) {
    if (!name) return NO;
    char lower[192];
    size_t len = strlen(name);
    if (len >= sizeof(lower)) len = sizeof(lower) - 1;
    for (size_t i = 0; i < len; i++) {
        char c = name[i];
        lower[i] = (c >= 'A' && c <= 'Z') ? (char)(c + 32) : c;
    }
    lower[len] = '\0';
    for (size_t k = 0; k < n; k++) {
        if (strstr(lower, keys[k])) return YES;
    }
    return NO;
}

// 类名或父类链命中任一关键字
static BOOL VBClassInFamily(Class cls, const char *const *keys, size_t n) {
    for (Class c = cls; c != Nil; c = class_getSuperclass(c)) {
        if (VBNameHasAny(class_getName(c), keys, n)) return YES;
    }
    return NO;
}

static Class *VBCopyAllClasses(int *outCount) {
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) { *outCount = 0; return NULL; }
    Class *list = (Class *)malloc(sizeof(Class) * (size_t)n);
    if (!list) { *outCount = 0; return NULL; }
    n = objc_getClassList(list, n);
    *outCount = n;
    return list;
}

// ===========================================================================
// 1. 原 IMP 表（class + sel → 原实现），保证 hook 可以回落
// ===========================================================================

typedef struct VBOrigEntry {
    Class cls;
    SEL   sel;
    IMP   orig;
    struct VBOrigEntry *next;
} VBOrigEntry;

static VBOrigEntry *g_origHead = NULL;

static void VBRememberOrig(Class cls, SEL sel, IMP orig) {
    for (VBOrigEntry *e = g_origHead; e; e = e->next) {
        if (e->cls == cls && sel_isEqual(e->sel, sel)) {
            e->orig = orig;
            return;
        }
    }
    VBOrigEntry *e = (VBOrigEntry *)calloc(1, sizeof(*e));
    if (!e) return;
    e->cls = cls;
    e->sel = sel;
    e->orig = orig;
    e->next = g_origHead;
    g_origHead = e;
}

static IMP VBOrig(Class cls, SEL sel) {
    for (VBOrigEntry *e = g_origHead; e; e = e->next) {
        if (e->cls == cls && sel_isEqual(e->sel, sel)) return e->orig;
    }
    // 回落：沿类链找第一个「不是我们自己」的实现
    for (Class c = cls; c != Nil; c = class_getSuperclass(c)) {
        Method m = class_getInstanceMethod(c, sel);
        if (!m) continue;
        IMP imp = method_getImplementation(m);
        const char *n = class_getName(c);
        (void)n;
        return imp;
    }
    return NULL;
}

// 安装 instance hook：记录原 IMP 后再替换
static BOOL VBHookInst(Class cls, const char *selName, IMP newImp) {
    if (!cls) return NO;
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    IMP cur = method_getImplementation(m);
    if (cur == newImp) return YES;              // 已装过
    VBRememberOrig(cls, sel, cur);
    const char *types = method_getTypeEncoding(m);
    if (class_addMethod(cls, sel, newImp, types)) return YES;
    m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    method_setImplementation(m, newImp);
    return YES;
}

static BOOL VBHookMeta(Class cls, const char *selName, IMP newImp) {
    if (!cls) return NO;
    SEL sel = sel_registerName(selName);
    Method m = class_getClassMethod(cls, sel);
    if (!m) return NO;
    IMP cur = method_getImplementation(m);
    if (cur == newImp) return YES;
    VBRememberOrig(object_getClass(cls), sel, cur);
    const char *types = method_getTypeEncoding(m);
    Class meta = object_getClass(cls);
    if (class_addMethod(meta, sel, newImp, types)) return YES;
    m = class_getClassMethod(cls, sel);
    if (!m) return NO;
    method_setImplementation(m, newImp);
    return YES;
}

// ===========================================================================
// A. App Group 容器重定向
//    自签 profile 没有 com.apple.security.application-groups，
//    containerURLForSecurityApplicationGroupIdentifier: 返回 nil，
//    Vidora 的 SwiftData store 与辅助同步目录全部落不了盘。
//    统一落到沙盒 Library/Application Support/ApplicationGroupContainers/<group>
// ===========================================================================

static NSURL *VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    if (![groupID isKindOfClass:[NSString class]] || groupID.length == 0) return nil;
    if ([groupID containsString:@"/"] || [groupID isEqualToString:@"."] ||
        [groupID isEqualToString:@".."]) return nil;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *base = [[fm URLsForDirectory:NSApplicationSupportDirectory
                              inDomains:NSUserDomainMask] firstObject];
    if (!base) base = [[fm URLsForDirectory:NSCachesDirectory
                                  inDomains:NSUserDomainMask] firstObject];
    if (!base) return nil;

    NSURL *root = [base URLByAppendingPathComponent:@"ApplicationGroupContainers"
                                         isDirectory:YES];
    NSURL *container = [root URLByAppendingPathComponent:groupID isDirectory:YES];

    // Vidora 会在容器里再拼 "Library/Application Support/<name>"，
    // 这里逐级建好，省掉 App 侧的错误分支
    NSArray<NSString *> *subs = @[ @"",
                                   @"Library",
                                   @"Library/Application Support",
                                   @"Library/Caches",
                                   @"Library/Preferences" ];
    for (NSString *sub in subs) {
        NSURL *dir = sub.length ? [container URLByAppendingPathComponent:sub isDirectory:YES]
                                : container;
        NSError *err = nil;
        if (![fm createDirectoryAtURL:dir withIntermediateDirectories:YES
                           attributes:nil error:&err]) {
            VB_LOG(@"mkdir failed %@ : %@", dir.lastPathComponent,
                   err.localizedDescription);
            return nil;
        }
    }
    return container;
}

// ===========================================================================
// B. CloudKit 探针（默认放行原实现）
//    真正的启动崩点已由 AOB 补丁把 ModelConfiguration.CloudKitDatabase
//    从 .automatic 改成 .none 处理，这里只留观测点。
// ===========================================================================

static id VBCKPassThrough(id self, SEL _cmd, ...) {
    IMP imp = VBOrig(object_getClass(self), _cmd);
    if (!imp) return nil;
    typedef id (*Fn0)(id, SEL);
    typedef id (*Fn1)(id, SEL, id);
    if (strcmp(sel_getName(_cmd), "containerWithIdentifier:") == 0) {
        // 类方法场景下只有一个显式参数，取不到变参时按 0 传
        return ((Fn1)imp)(self, _cmd, nil);
    }
    return ((Fn0)imp)(self, _cmd);
}

// ===========================================================================
// C. UserDefaults 家族键通配
//    判定键在不同版本里叫 isPro / hasPro / isVIP / isMember / entitlement...
//    统一按关键字命中；未命中一律回落原实现。
// ===========================================================================

static NSString *const VBProIDValue = @"vidora_pro";

static BOOL VBIsProBoolKey(NSString *key) {
    if (![key isKindOfClass:[NSString class]]) return NO;
    if (key.length == 0 || key.length > 64) return NO;
    NSString *lower = key.lowercaseString;
    if ([lower containsString:@"pro"]) return YES;
    if ([lower containsString:@"vip"]) return YES;
    if ([lower containsString:@"entitle"]) return YES;
    if ([lower containsString:@"lifetime"]) return YES;
    if ([lower containsString:@"member"]) return YES;
    if ([lower containsString:@"purchased"]) return YES;
    if ([lower containsString:@"unlock"]) return YES;
    return NO;
}

static BOOL VBIsProIDKey(NSString *key) {
    if (![key isKindOfClass:[NSString class]]) return NO;
    NSString *lower = key.lowercaseString;
    return [lower isEqualToString:@"proid"] ||
           [lower isEqualToString:@"vipid"] ||
           [lower isEqualToString:@"pro_id"];
}

static NSString *VBDateString(void) {
    // SwiftData / JSONEncoder(.deferredToDate) 期望
    // timeIntervalSinceReferenceDate 的数字文本
    return [NSString stringWithFormat:@"%.6f",
            [[NSDate date] timeIntervalSinceReferenceDate]];
}

// 命中的类 + selector → 原 IMP
static id VB_objectForKey(id self, SEL _cmd, NSString *key) {
    if (VBIsProBoolKey(key)) return @YES;
    if (VBIsProIDKey(key)) return VBProIDValue;
    IMP imp = VBOrig(object_getClass(self), _cmd);
    if (!imp) return nil;
    return ((id (*)(id, SEL, NSString *))imp)(self, _cmd, key);
}

static BOOL VB_boolForKey(id self, SEL _cmd, NSString *key) {
    if (VBIsProBoolKey(key)) return YES;
    IMP imp = VBOrig(object_getClass(self), _cmd);
    if (!imp) return NO;
    return ((BOOL (*)(id, SEL, NSString *))imp)(self, _cmd, key);
}

static long long VB_integerForKey(id self, SEL _cmd, NSString *key) {
    if (VBIsProBoolKey(key)) return 1;
    IMP imp = VBOrig(object_getClass(self), _cmd);
    if (!imp) return 0;
    return ((long long (*)(id, SEL, NSString *))imp)(self, _cmd, key);
}

static NSString *VB_stringForKey(id self, SEL _cmd, NSString *key) {
    if (VBIsProIDKey(key)) return VBProIDValue;
    IMP imp = VBOrig(object_getClass(self), _cmd);
    if (!imp) return nil;
    return ((NSString *(*)(id, SEL, NSString *))imp)(self, _cmd, key);
}

static void VBInstallDefaultsHooks(void) {
    static const char *sels[] = { "objectForKey:", "boolForKey:",
                                  "integerForKey:", "stringForKey:" };
    static IMP imps[] = { (IMP)VB_objectForKey, (IMP)VB_boolForKey,
                          (IMP)VB_integerForKey, (IMP)VB_stringForKey };

    int n = 0;
    Class *list = VBCopyAllClasses(&n);
    if (!list) return;

    int visited = 0, hooked = 0;
    for (int i = 0; i < n; i++) {
        Class c = list[i];
        if (!c) continue;
        // NSUserDefaults 是类簇，真身是私有子类，必须逐个命中
        if (!VBClassInFamily(c, (const char *const[]){ "userdefaults" }, 1)) continue;
        visited++;
        for (size_t k = 0; k < sizeof(sels) / sizeof(*sels); k++) {
            if (VBHookInst(c, sels[k], imps[k])) hooked++;
        }
    }
    free(list);
    VB_LOG(@"defaults classes visited=%d hooked=%d", visited, hooked);
}

// 先把 Vidora 的 entitlement id 落盘，避免读取路径拿到空串
static void VBSeedProDefaults(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    for (NSString *k in @[ @"isPro", @"hasPro", @"isVIP", @"isMember",
                          @"proId", @"ProId", @"vidora_pro" ]) {
        [d setBool:YES forKey:k];
    }
    [d setObject:VBProIDValue forKey:@"proId"];
    [d synchronize];
}

// ===========================================================================
// 入口
// ===========================================================================

@interface VidoraBypass : NSObject
@end

@implementation VidoraBypass

+ (void)load {
    VB_LOG(@"init (wildcard build)");

    // A. App Group
    Class fm = objc_getClass("NSFileManager");
    if (fm && VBHookInst(fm, "containerURLForSecurityApplicationGroupIdentifier:",
                         (IMP)VBAppGroupURL)) {
        VB_LOG(@"hook -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:]");
    }

    // B. CloudKit 探针
    Class ck = objc_getClass("CKContainer");
    if (ck) {
        VBHookMeta(ck, "defaultContainer", (IMP)VBCKPassThrough);
        VBHookMeta(ck, "containerWithIdentifier:", (IMP)VBCKPassThrough);
    }

    // C. UserDefaults
    VBInstallDefaultsHooks();
    VBSeedProDefaults();

    VB_LOG(@"done");
}

@end
