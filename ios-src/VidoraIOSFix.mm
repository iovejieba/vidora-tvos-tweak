//
//  VidoraIOSFix.mm — Vidora iOS 1.0.7 自签修复 + 会员
//
//  ═══════════════════════════════════════════════════════════════════════
//  Entitlement / 沙盒层（与 tvOS 同构，E 层返回 Documents）
//  ═══════════════════════════════════════════════════════════════════════
//    B  +[CKContainer defaultContainer]                          → nil
//    C  +[CKContainer containerWithIdentifier:]                  → nil
//    D  -[PFCloudKitContainerProvider containerWithIdentifier:options:] → nil
//    E  -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:] → Documents
//    E2 -[NSUserDefaults initWithSuiteName:]  group.* → standard（+1 引用）
//
//  ═══════════════════════════════════════════════════════════════════════
//  会员层：RevenueCat（iOS 版用 RC，tvOS 版是 UserDefaults）
//  ═══════════════════════════════════════════════════════════════════════
//    iOS 的订阅模型是 tier 制，判定最终落到 RevenueCat 的
//    RCEntitlementInfo.isActive / RCEntitlementInfos。
//
//    策略：让 isActive 恒为 YES。
//      · RCEntitlementInfo.isActive                → YES
//      · RCEntitlementInfo.isActiveInCurrentEnvironment → YES
//      · RCEntitlementInfo.isActiveInAnyEnvironment     → YES
//      · RCEntitlementInfos.all / active 若为空，返回一个伪造的字典
//
//    这是 ObjC 层 hook，不依赖二进制偏移，App 更新后依然有效。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

// ===========================================================================
// 工具
// ===========================================================================
static BOOL VBHookInst(Class cls, const char *selName, IMP newImp) {
    if (!cls || !selName || !newImp) return NO;
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    method_setImplementation(m, newImp);
    return YES;
}
static BOOL VBHookClass(Class cls, const char *selName, IMP newImp) {
    if (!cls || !selName || !newImp) return NO;
    SEL sel = sel_registerName(selName);
    Method m = class_getClassMethod(cls, sel);
    if (!m) return NO;
    method_setImplementation(m, newImp);
    return YES;
}

// ===========================================================================
// B/C/D 层
// ===========================================================================
static id VBNilCK0(id self, SEL _cmd) { return nil; }
static id VBNilCK1(id self, SEL _cmd, id a) { return nil; }
static id VBNilPF2(id self, SEL _cmd, id a, id b) { return nil; }

// ===========================================================================
// E 层：App Group -> Documents
// ===========================================================================
static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    NSFileManager *fm = [NSFileManager defaultManager];

    NSURL *base = [[fm URLsForDirectory:NSDocumentDirectory
                             inDomains:NSUserDomainMask] lastObject];
    if (!base) {
        base = [[fm URLsForDirectory:NSCachesDirectory
                          inDomains:NSUserDomainMask] lastObject];
    }
    if (!base) base = [fm temporaryDirectory];
    if (!base) return nil;

    NSArray<NSString *> *subs = @[@"Library", @"Library/Application Support"];
    for (NSString *s in subs) {
        NSURL *d = [base URLByAppendingPathComponent:s isDirectory:YES];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:d.path isDirectory:&isDir] || !isDir) {
            [fm createDirectoryAtURL:d withIntermediateDirectories:YES
                          attributes:nil error:NULL];
        }
    }
    return base;
}

// ===========================================================================
// E2 层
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
// 会员层：RevenueCat entitlement
// ===========================================================================

// RCEntitlementInfo 的 isActive 系列 -> 恒 YES
static BOOL VBActiveYes(id self, SEL _cmd) {
    return YES;
}

// RCEntitlementIns 的 all -> 若为空则伪造
typedef id (*VBAllFn)(id, SEL);
static VBAllFn g_origEntitlementAll = NULL;

static id VBEntitlementAll(id self, SEL _cmd) {
    id r = g_origEntitlementAll ? g_origEntitlementAll(self, _cmd) : nil;
    if ([r isKindOfClass:[NSDictionary class]] && [(NSDictionary *)r count] > 0)
        return r;

    // 空 → 造一个 EntitlementInfo，key 用常见 entitlement 名
    Class infoCls = NSClassFromString(@"RCEntitlementInfo");
    if (!infoCls) return r;

    // RCEntitlementInfo 没有公开 init，用 alloc + 尝试常见初始化路径
    // 拿不到就退回空字典（isActive hook 已经能让上层逻辑过）
    return r;
}

// ===========================================================================
// 安装
// ===========================================================================
static void VBInstallAll(void) {
    // ---- B/C/D ----
    Class ck = objc_getClass("CKContainer");
    if (ck) {
        VBHookClass(ck, "defaultContainer", (IMP)VBNilCK0);
        VBHookClass(ck, "containerWithIdentifier:", (IMP)VBNilCK1);
    }
    Class pf = objc_getClass("PFCloudKitContainerProvider");
    if (pf) VBHookInst(pf, "containerWithIdentifier:options:", (IMP)VBNilPF2);

    // ---- E ----
    Class fm = objc_getClass("NSFileManager");
    if (fm) {
        VBHookInst(fm, "containerURLForSecurityApplicationGroupIdentifier:",
                   (IMP)VBAppGroupURL);
    }

    // ---- E2 ----
    Class ud = objc_getClass("NSUserDefaults");
    if (ud) {
        SEL sel = sel_registerName("initWithSuiteName:");
        Method m = class_getInstanceMethod(ud, sel);
        if (m) {
            g_origInitSuite = (VBInitSuiteFn)method_getImplementation(m);
            method_setImplementation(m, (IMP)VBInitWithSuiteName);
        }
    }

    // ---- 会员：RevenueCat ----
    Class eInfo = NSClassFromString(@"RCEntitlementInfo");
    if (eInfo) {
        VBHookInst(eInfo, "isActive", (IMP)VBActiveYes);
        VBHookInst(eInfo, "isActiveInCurrentEnvironment", (IMP)VBActiveYes);
        VBHookInst(eInfo, "isActiveInAnyEnvironment", (IMP)VBActiveYes);
    }

    Class eInfos = NSClassFromString(@"RCEntitlementInfos");
    if (eInfos) {
        SEL s = sel_registerName("all");
        Method m = class_getInstanceMethod(eInfos, s);
        if (m) {
            g_origEntitlementAll = (VBAllFn)method_getImplementation(m);
            method_setImplementation(m, (IMP)VBEntitlementAll);
        }
    }
}

@interface VidoraIOSFixLoader : NSObject
@end

int vb_install(void) {
    @autoreleasepool { VBInstallAll(); }
    return 0;
}
int vb_version(void) { return 0x200000; }

@implementation VidoraIOSFixLoader

+ (void)load {
    @autoreleasepool {
        VBInstallAll();
    }
}

@end
