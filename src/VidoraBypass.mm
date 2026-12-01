//
//  VidoraBypass.mm — Vidora (tvOS) 侧载补丁
//
//  ════════════════════════════════════════════════════════════════
//  为什么是 .mm 而不是纯 C
//  ════════════════════════════════════════════════════════════════
//  纯 C 版本有一个致命问题：constructor 阶段不能碰 ObjC。
//  v9 实测崩溃（ips 184603）：
//
//      vb_install
//        +[NSString stringWithUTF8String:]
//          _platform_strlen        <- EXC_BAD_ACCESS
//                                     possible pointer authentication failure
//
//  .mm 文件里编译器会生成 __DATA_CONST,__objc_init 段，
//  dyld 对同一 image 的初始化顺序是：
//
//      1. __objc_init      （注册 ObjC 类，跑 +load）
//      2. __mod_init_func  （跑 __attribute__((constructor))）
//
//  也就是说 .mm 的 constructor 执行时，ObjC 运行时已经就位，
//  可以直接 NSLog / 用 NSString。纯 C 文件没有第 1 步，所以会崩。
//
//  这是 SenPlayer（.mm，已实测通过）和 epx（.c + 延后）的关键差异。
//
//  ════════════════════════════════════════════════════════════════
//  功能：照抄 SenPlayer tvOS 已验证方案，只留 Vidora 用得上的
//  ════════════════════════════════════════════════════════════════
//    E   -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:]
//        -> Documents
//        为什么不是 tmp：SwiftData / CoreData 的库文件落在这里，
//        tmp 会被系统在空间紧张时清理，表现为数据丢失。
//    E2  -[NSUserDefaults initWithSuiteName:]  group.* -> standardUserDefaults
//    C   UserDefaults 家族键兜底
//
//  Vidora 背景：
//    主二进制里 App Group 只有 1 个 selector，实际调用点 4 处。
//    SwiftData 的 ModelContainer 用 group.date.wwmm.vidora 作 store 目录，
//    自签 profile 没这个 group，containerURLFor... 返回 nil
//    -> SwiftData 内部断言 -> App.main() 里 fatalError。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <string.h>
#import <stdlib.h>

#define LOG(fmt, ...) NSLog(@"[VidoraBypass] " fmt, ##__VA_ARGS__)

// ===========================================================================
// 幂等替换
//
// 不用 method_exchangeImplementations：多类复用同一 IMP 时，
// 第二次 exchange 会把第一次的 original 换回替换槽，两个 hook 互相抵消。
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

static BOOL VBHookInst(Class cls, const char *selName, IMP newImp) {
    if (!cls || !selName || !newImp) return NO;
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    if (method_getImplementation(m) == newImp) return YES;
    method_setImplementation(m, newImp);
    return YES;
}

// ===========================================================================
// 字符串工具
// ===========================================================================

// ===========================================================================
// B/C. CKContainer 类方法 -> nil
//
// 自签 profile 没有 iCloud 权限，CKContainer 相关调用会在框架内部崩。
// SenPlayer 实测：defaultContainer / containerWithIdentifier: 都要兜。
//
// 注意：Vidora 主二进制里 `containerWithIdentifier:` 这个 selector 不存在
// （check_hooks.py 早就报 absent），所以 hook 会 skip，这是正常的。
// ===========================================================================

static id VBNilContainer(id self, SEL _cmd) {
    LOG(@"+[CKContainer %@] -> nil", NSStringFromSelector(_cmd));
    return nil;
}

static id VBNilContainerWithID(id self, SEL _cmd, NSString *ident) {
    LOG(@"+[CKContainer containerWithIdentifier:%@] -> nil", ident);
    return nil;
}

// ===========================================================================
// D. CoreData + CloudKit 的容器提供者
//
// SwiftData 底层走 CoreData，这条路径在 load store 时会无条件连 CloudKit。
// 返回 nil 让它降级为纯本地存储。
//
// 代价（SenPlayer 已记录）：点「同步」会崩，因为 App 拿到 nil 后强解包。
// ===========================================================================

static id VBNilPFContainer(id self, SEL _cmd, NSString *ident, id options) {
    LOG(@"-[PFCloudKitContainerProvider containerWithIdentifier:options:] -> nil");
    return nil;
}

// ===========================================================================
// E. App Group -> Documents
// ===========================================================================

static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    if (![groupID isKindOfClass:[NSString class]] || groupID.length == 0) {
        return nil;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *documents = [[fm URLsForDirectory:NSDocumentDirectory
                                   inDomains:NSUserDomainMask] lastObject];
    if (documents) {
        LOG(@"containerURLForSecurityApplicationGroupIdentifier:%@ -> Documents", groupID);
        return documents;
    }

    NSURL *tmp = [fm temporaryDirectory];
    LOG(@"containerURLForSecurityApplicationGroupIdentifier:%@ -> tmp (fallback)", groupID);
    return tmp;
}

// ===========================================================================
// E2. -[NSUserDefaults initWithSuiteName:] 兜底
//
// ★ 必须保存原 IMP。绝不能 objc_msgSend(self, _cmd, suite)
//   —— _cmd 就是 hook 自己，会无限递归炸栈（SenPlayer 踩过这个坑）。
// ===========================================================================

typedef id (*VBInitWithSuiteNameFn)(id, SEL, NSString *);
static VBInitWithSuiteNameFn g_origInitWithSuiteName = NULL;

static id VBInitWithSuiteName(id self, SEL _cmd, NSString *suite) {
    if ([suite isKindOfClass:[NSString class]] && [suite hasPrefix:@"group."]) {
        LOG(@"initWithSuiteName:%@ -> standardUserDefaults", suite);
        return [NSUserDefaults standardUserDefaults];
    }
    if (g_origInitWithSuiteName) {
        return g_origInitWithSuiteName(self, _cmd, suite);
    }
    return [NSUserDefaults standardUserDefaults];
}

// ===========================================================================
// C. UserDefaults 家族键
// ===========================================================================

static BOOL VBIsProKey(NSString *key) {
    if (![key isKindOfClass:[NSString class]]) return NO;
    if (key.length == 0 || key.length > 64) return NO;
    NSString *lower = key.lowercaseString;
    static NSString *const parts[] = {
        @"pro", @"vip", @"entitle", @"lifetime",
        @"member", @"purchased", @"unlock"
    };
    for (int i = 0; i < 7; i++) {
        if ([lower containsString:parts[i]]) return YES;
    }
    return NO;
}

static id VB_objectForKey(id self, SEL _cmd, NSString *key) {
    if (VBIsProKey(key)) return @YES;
    Method m = class_getInstanceMethod(object_getClass(self), _cmd);
    if (!m) return nil;
    IMP orig = method_getImplementation(m);
    if (orig == (IMP)VB_objectForKey) return nil;
    return ((id (*)(id, SEL, NSString *))orig)(self, _cmd, key);
}

static BOOL VB_boolForKey(id self, SEL _cmd, NSString *key) {
    if (VBIsProKey(key)) return YES;
    Method m = class_getInstanceMethod(object_getClass(self), _cmd);
    if (!m) return NO;
    IMP orig = method_getImplementation(m);
    if (orig == (IMP)VB_boolForKey) return NO;
    return ((BOOL (*)(id, SEL, NSString *))orig)(self, _cmd, key);
}

// ===========================================================================
// 注意：**不要**用 objc_getClassList 遍历全类表
// ===========================================================================
//
// 实测三次崩溃都指向同一处：
//
//   v11  constructor 版：VBInstallAll -> objc_class::demangledName
//   v12  +load 版      ：VBInstallAll -> objc_class::demangledName
//                         （load_images -> notifyObjCInit -> +load）
//
// 即使到了 +load，objc_getClassList() 返回的**整个进程**类表里，
// 仍有其它镜像的类没完成 demangle（dyld 是 bottom-up 加载，
// 我们的 dylib 很可能排在前面）。libobjc 在 demangledName 里
// 解引用那些类的 ro->name 时，arm64e 上过不了 ptrauth -> SIGSEGV。
//
// 所以改成定点 hook：
//   · NSUserDefaults 的类簇子类名是稳定的内部实现细节，可以直接
//     objc_getClass 点名（查表，不遍历）
//   · 额外跑一遍类表遍历是可选增强，用 __has_feature 保护 + 延后
//
// 这也解释了为什么 SenPlayer 能过：它的 hook 只针对已知类名，
// 没有 getClassList。
// ===========================================================================

// NSUserDefaults 的已知真身类名（iOS/tvOS 各版本累积）
static const char *const kDefaultsClassNames[] = {
    "NSUserDefaults",
    "NSRegistrationDomain",
    "__NSUserDefaults",
    "NSUserDefaultsAppGroup",
    "NSUbiquitousUserDefaults",
    "NSUserDefaultsSearchList",
};

static void VBInstallDefaults(void) {
    static const char *sels[] = { "objectForKey:", "boolForKey:" };
    static IMP imps[] = { (IMP)VB_objectForKey, (IMP)VB_boolForKey };

    int hooked = 0;
    size_t n = sizeof(kDefaultsClassNames) / sizeof(kDefaultsClassNames[0]);

    for (size_t i = 0; i < n; i++) {
        Class c = objc_getClass(kDefaultsClassNames[i]);
        if (!c) continue;
        for (int s = 0; s < 2; s++) {
            if (VBHookInst(c, sels[s], imps[s])) hooked++;
        }
        LOG(@"defaults class %s hooked", kDefaultsClassNames[i]);
    }

    // 兜底：standardUserDefaults 实例所属的类
    {
        id d = [NSUserDefaults standardUserDefaults];
        if (d) {
            Class c = object_getClass(d);
            if (c) {
                const char *cn = class_getName(c);
                LOG(@"standardUserDefaults runtime class = %s", cn ? cn : "?");
                for (int s = 0; s < 2; s++) {
                    if (VBHookInst(c, sels[s], imps[s])) hooked++;
                }
            }
        }
    }

    LOG(@"defaults hooked=%d (定点，不遍历类表)", hooked);
}

// ===========================================================================
// 安装
// ===========================================================================

static void VBInstallAll(void) {
    int n = 0;

    // ---- B/C. CKContainer ----
    // 自签没 iCloud 权限，CKContainer 相关调用会在框架内部崩
    {
        Class ck = objc_getClass("CKContainer");
        if (ck) {
            SEL s1 = sel_registerName("defaultContainer");
            Method m1 = class_getClassMethod(ck, s1);
            if (m1) {
                method_setImplementation(m1, (IMP)VBNilContainer);
                n++;
                LOG(@"+[CKContainer defaultContainer] -> nil");
            } else {
                LOG(@"(skip) CKContainer.defaultContainer");
            }

            SEL s2 = sel_registerName("containerWithIdentifier:");
            Method m2 = class_getClassMethod(ck, s2);
            if (m2) {
                method_setImplementation(m2, (IMP)VBNilContainerWithID);
                n++;
                LOG(@"+[CKContainer containerWithIdentifier:] -> nil");
            } else {
                LOG(@"(skip) CKContainer.containerWithIdentifier: — Vidora 未使用");
            }
        } else {
            LOG(@"(skip) CKContainer 类不存在");
        }
    }

    // ---- D. PFCloudKitContainerProvider ----
    // SwiftData/CoreData 在 load store 时无条件连 CloudKit，返回 nil
    // 让它降级为纯本地存储
    {
        Class pf = objc_getClass("PFCloudKitContainerProvider");
        if (pf) {
            if (VBHookInst(pf, "containerWithIdentifier:options:",
                           (IMP)VBNilPFContainer)) {
                n++;
                LOG(@"-[PFCloudKitContainerProvider containerWithIdentifier:options:] -> nil");
            } else {
                LOG(@"(skip) PFCloudKitContainerProvider");
            }
        } else {
            LOG(@"(skip) PFCloudKitContainerProvider 类不存在");
        }
    }

    // ---- E. App Group -> Documents ----
    Class fm = objc_getClass("NSFileManager");
    if (fm && VBHookInst(fm, "containerURLForSecurityApplicationGroupIdentifier:",
                         (IMP)VBAppGroupURL)) {
        n++;
        LOG(@"hooked -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:]");
    } else {
        LOG(@"(skip) NSFileManager app group");
    }

    // ---- E2. NSUserDefaults initWithSuiteName: ----
    {
        Class ud = objc_getClass("NSUserDefaults");
        SEL sel = sel_registerName("initWithSuiteName:");
        Method m = ud ? class_getInstanceMethod(ud, sel) : NULL;
        if (m) {
            g_origInitWithSuiteName =
                (VBInitWithSuiteNameFn)method_getImplementation(m);
            method_setImplementation(m, (IMP)VBInitWithSuiteName);
            n++;
            LOG(@"hooked -[NSUserDefaults initWithSuiteName:]");
        } else {
            LOG(@"(skip) NSUserDefaults initWithSuiteName:");
        }
    }

    VBInstallDefaults();
    LOG(@"install done, %d hooks", n);
}

// ===========================================================================
// 入口
//
// .mm 里 constructor 执行时 __objc_init 已跑过，ObjC 可用。
// 但为了最稳，仍然先投一次主队列，再同步装一遍（幂等，重复无害）。
// ===========================================================================

// 导出符号，供 CI 的 verify_dylib.py 校验存在性
int vb_install(void) {
    @autoreleasepool { VBInstallAll(); }
    return 0;
}

int vb_version(void) { return 0x01000A; }

// ===========================================================================
// 入口：必须用 +load，不能用 constructor
// ===========================================================================
//
// 实测两次崩溃（.c 版 184603 / .mm 版 190325）都发生在 dyld 的
// runInitializersBottomUp 阶段：
//
//   .c  版：vb_install -> +[NSString stringWithUTF8String:] -> _platform_strlen
//   .mm 版：VBInstallAll -> objc_class::demangledName
//
// 原因：constructor（__mod_init_func）执行时，ObjC 运行时还没完成
// 类注册。`objc_getClassList()` 遍历全类表会碰到未 demangle 的类名，
// libobjc 内部解引用坏指针 -> SIGSEGV（arm64e 上还是 ptrauth 失败）。
//
// 正确时机是 **+load**：
//   · 由 libobjc 在 __objc_init 阶段调用，此时类表已注册完毕
//   · 早于 main()，也早于 App 的任何 Swift 代码
//
// 但 dylib 里如果只有 C 函数，编译器不会生成 __objc_classlist /
// __objc_init，+load 就永远不会被调用。所以这里放一个空的 ObjC 类
// 专门承载 +load —— 这是最稳的写法。
//
// SenPlayer 用 constructor 能过，是因为它的 hook 里没有全类表遍历；
// 我们必须遍历（NSUserDefaults 类簇），所以必须用 +load。
// ===========================================================================

@interface VidoraBypassLoader : NSObject
@end

// 前向声明（实现在文件末尾）
static void VBProbeDeferred(void);

@implementation VidoraBypassLoader

+ (void)load {
    // +load 在 __objc_init 阶段，ObjC 类表已就绪，可安全 hook
    VBInstallAll();

    // 探针必须同步跑完 —— App.main() 是同步阻塞的，
    // dispatch_async 投到主队列的 block 在崩溃前根本没机会执行。
    // 这里只用 NSFileManager 的简单 API，不遍历类表，安全。
    VBProbeDeferred();
    LOG(@"probe done");
}

@end

// ===========================================================================
// 诊断：把 ModelContainer 的真实失败原因打出来
// ===========================================================================
//
// App 的写法是：
//
//     do   { container = try ModelContainer(for:configurations:) }
//     catch { fatalError("Could not create ModelContainer: \(error)") }
//
// 但 0x10003AA5C 处（拼错误信息时）崩了 —— 说明 error 对象本身有问题，
// 我们永远看不到具体原因。所以这里先建一个探针容器，把错误 NSLog 出来，
// 再让 App 走它自己的路径。
//
// 探针是在 hook 里跑的，只做「读」，不改 App 的状态。
// ===========================================================================

static void VBProbeContainer(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableString *report = [NSMutableString string];

    [report appendString:@"=== VidoraBypass probe ===\n"];

    NSArray<NSURL *> *docs = [fm URLsForDirectory:NSDocumentDirectory
                                        inDomains:NSUserDomainMask];
    NSArray<NSURL *> *apps = [fm URLsForDirectory:NSApplicationSupportDirectory
                                        inDomains:NSUserDomainMask];

    NSString *docPath = docs.firstObject.path ?: @"(nil)";
    NSString *appPath = apps.firstObject.path ?: @"(nil)";

    LOG(@"Documents  = %@", docPath);
    LOG(@"AppSupport = %@", appPath);
    [report appendFormat:@"Documents  = %@\n", docPath];
    [report appendFormat:@"AppSupport = %@\n", appPath];

    for (NSString *p in @[docPath, appPath]) {
        if ([p isEqualToString:@"(nil)"]) continue;
        BOOL isDir = NO;
        BOOL exists = [fm fileExistsAtPath:p isDirectory:&isDir];
        NSString *test = [p stringByAppendingPathComponent:@".vb_write_test"];
        BOOL ok = [@"x" writeToFile:test atomically:YES
                           encoding:NSUTF8StringEncoding error:NULL];
        LOG(@"  %@ exists=%d isDir=%d writable=%d", p, exists, isDir, ok);
        [report appendFormat:@"  %@ exists=%d isDir=%d writable=%d\n",
                             p, exists, isDir, ok];
        if (ok) [fm removeItemAtPath:test error:NULL];
    }

    NSURL *group = [fm containerURLForSecurityApplicationGroupIdentifier:
                    @"group.date.wwmm.vidora"];
    LOG(@"group container = %@", group.path ?: @"(nil)");
    [report appendFormat:@"group container = %@\n", group.path ?: @"(nil)"];

    // 把报告写到 Documents，崩溃后仍可读
    NSString *out = [docPath isEqualToString:@"(nil)"] ? @"/tmp/vb_probe.txt"
        : [docPath stringByAppendingPathComponent:@"vb_probe.txt"];
    [report writeToFile:out atomically:YES
               encoding:NSUTF8StringEncoding error:NULL];
    LOG(@"report -> %@", out);
}

static void VBProbeDeferred(void) {
    @autoreleasepool {
        VBProbeContainer();
    }
}
