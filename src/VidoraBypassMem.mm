//
//  VidoraBypassMem.mm — 五层（修 E2 引用计数）
//
//  ═══════════════════════════════════════════════════════════════════════
//  演进（ips 支撑）
//  ═══════════════════════════════════════════════════════════════════════
//    ... V 包 → 崩 CKSyncEngine.init（B/C 层副作用）
//    X 包 → 跳过 sub_10024FF28 后，**App 首次跑进 CFRunLoop**！
//           崩在 +[NSUserDefaults standardUserDefaults]
//           ← objc_retain_x8 → KERN_INVALID_ADDRESS
//
//  ⇒ 根因：E2 层 VBInitWithSuiteName 直接返回 standardUserDefaults 单例，
//    但 init 系列方法要求返回 **+1 引用**（ARC 语义）。
//    调用方按 +1 释放 → 单例引用计数失衡 → objc_retain 拿到已释放内存。
//
//  ═══════════════════════════════════════════════════════════════════════
//  修复
//  ═══════════════════════════════════════════════════════════════════════
//    group.* 的 suite 改用 sharedUserDefaults 并显式 retain，
//    满足 init 的 +1 契约：return [[NSUserDefaults standardUserDefaults] retain];
//
//    （在 ARC 下用 objc_retain 显式 +1）
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

// ===========================================================================
// 钩子工具
// ===========================================================================

static BOOL VBHookInst(Class cls, const char *selName, IMP newImp) {
    if (!cls || !selName || !newImp) return NO;
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    if (method_getImplementation(m) == newImp) return YES;
    method_setImplementation(m, newImp);
    return YES;
}

static BOOL VBHookClass(Class cls, const char *selName, IMP newImp) {
    if (!cls || !selName || !newImp) return NO;
    SEL sel = sel_registerName(selName);
    Method m = class_getClassMethod(cls, sel);
    if (!m) return NO;
    if (method_getImplementation(m) == newImp) return YES;
    method_setImplementation(m, newImp);
    return YES;
}

// ===========================================================================
// B/C. CKContainer → nil
// ===========================================================================

static id VBNilCK0(id self, SEL _cmd) { return nil; }
static id VBNilCK1(id self, SEL _cmd, id a) { return nil; }

// ===========================================================================
// D. PFCloudKitContainerProvider → nil
// ===========================================================================

static id VBNilPF2(id self, SEL _cmd, id a, id b) { return nil; }

// ===========================================================================
// E. App Group → Documents
// ===========================================================================

static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *docs = [[fm URLsForDirectory:NSDocumentDirectory
                             inDomains:NSUserDomainMask] lastObject];
    if (!docs) docs = [fm temporaryDirectory];

    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *subs = @[
            @"Library",
            @"Library/Application Support",
            @"Library/Caches",
        ];
        for (NSString *s in subs) {
            NSURL *d = [docs URLByAppendingPathComponent:s isDirectory:YES];
            [fm createDirectoryAtURL:d withIntermediateDirectories:YES
                          attributes:nil error:NULL];
        }
    });
    return docs;
}

// ===========================================================================
// E2. initWithSuiteName: — 修 +1 引用契约
//
//  init 系列必须返回 +1 引用。standardUserDefaults 是单例，
//  直接返回会让调用方多 release 一次 → 单例被释放 → 后续 objc_retain 崩。
//
//  这里显式 retain 再返回，满足契约。
// ===========================================================================

typedef id (*VBInitSuiteFn)(id, SEL, NSString *);
static VBInitSuiteFn g_origInitSuite = NULL;

static id VBInitWithSuiteName(id self, SEL _cmd, NSString *suite) {
    if ([suite isKindOfClass:[NSString class]] && [suite hasPrefix:@"group."]) {
        NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
        return (__bridge id)CFRetain((__bridge CFTypeRef)u);
    }
    if (g_origInitSuite) return g_origInitSuite(self, _cmd, suite);
    return nil;
}

// ===========================================================================
// 安装
// ===========================================================================

static void VBInstallAll(void) {
    Class ck = objc_getClass("CKContainer");
    if (ck) {
        VBHookClass(ck, "defaultContainer", (IMP)VBNilCK0);
        VBHookClass(ck, "containerWithIdentifier:", (IMP)VBNilCK1);
    }

    Class pf = objc_getClass("PFCloudKitContainerProvider");
    if (pf) {
        VBHookInst(pf, "containerWithIdentifier:options:", (IMP)VBNilPF2);
    }

    Class fm = objc_getClass("NSFileManager");
    if (fm) {
        VBHookInst(fm, "containerURLForSecurityApplicationGroupIdentifier:",
                   (IMP)VBAppGroupURL);
    }

    Class ud = objc_getClass("NSUserDefaults");
    if (ud) {
        SEL sel = sel_registerName("initWithSuiteName:");
        Method m = class_getInstanceMethod(ud, sel);
        if (m) {
            g_origInitSuite = (VBInitSuiteFn)method_getImplementation(m);
            method_setImplementation(m, (IMP)VBInitWithSuiteName);
        }
    }
}

@interface VidoraBypassLoader : NSObject
@end

int vb_install(void) {
    @autoreleasepool { VBInstallAll(); }
    return 0;
}
int vb_version(void) { return 0x060000; }

@implementation VidoraBypassLoader

+ (void)load {
    @autoreleasepool {
        VBInstallAll();
    }
}

@end
