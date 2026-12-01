//
//  VidoraBypassMem.mm — 内存库 + 完整五层拦截
//
//  ═══════════════════════════════════════════════════════════════════
//  演进（每步有 ips 支撑）
//  ═══════════════════════════════════════════════════════════════════
//    v1  0xAABB0001 → SwiftData 调用 ObjC app group 方法（hook 有效）
//    v2  0xAABB0004 → Documents 存在但写文件失败
//    v3  T 包       → 探针误报，但栈已进 sub_100535D0C
//                     ⇒ 四个 ModelContainer 全过（内存库生效）
//    v4  U 包       → 崩在 CloudKit 框架内部
//                     CloudKit ← dispatch_once ← sub_10024FF28
//                     ← sub_100535D0C ← sub_10003B598 ← App.main
//                     ⇒ 需要 B/C/D 层拦截 CKContainer
//
//  ═══════════════════════════════════════════════════════════════════
//  五层（对齐 SenPlayer tvOS 已实测方案）
//  ═══════════════════════════════════════════════════════════════════
//    B  +[CKContainer defaultContainer]                    → nil
//    C  +[CKContainer containerWithIdentifier:]            → nil
//    D  -[PFCloudKitContainerProvider containerWithIdentifier:options:] → nil
//    E  -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:] → Documents
//    E2 -[NSUserDefaults initWithSuiteName:]   group.* → standardUserDefaults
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
// B/C. CKContainer
// ===========================================================================

static id VBNilCK0(id self, SEL _cmd) {
    return nil;
}
static id VBNilCK1(id self, SEL _cmd, id a) {
    return nil;
}

// ===========================================================================
// D. PFCloudKitContainerProvider
// ===========================================================================

static id VBNilPF2(id self, SEL _cmd, id a, id b) {
    return nil;
}

// ===========================================================================
// E. App Group -> Documents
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
// E2. initWithSuiteName:
// ===========================================================================

typedef id (*VBInitSuiteFn)(id, SEL, NSString *);
static VBInitSuiteFn g_origInitSuite = NULL;

static id VBInitWithSuiteName(id self, SEL _cmd, NSString *suite) {
    if ([suite isKindOfClass:[NSString class]] && [suite hasPrefix:@"group."]) {
        return [NSUserDefaults standardUserDefaults];
    }
    if (g_origInitSuite) return g_origInitSuite(self, _cmd, suite);
    return [NSUserDefaults standardUserDefaults];
}

// ===========================================================================
// 安装
// ===========================================================================

static void VBInstallAll(void) {
    // B/C
    Class ck = objc_getClass("CKContainer");
    if (ck) {
        VBHookClass(ck, "defaultContainer", (IMP)VBNilCK0);
        VBHookClass(ck, "containerWithIdentifier:", (IMP)VBNilCK1);
    }

    // D
    Class pf = objc_getClass("PFCloudKitContainerProvider");
    if (pf) {
        VBHookInst(pf, "containerWithIdentifier:options:", (IMP)VBNilPF2);
    }

    // E
    Class fm = objc_getClass("NSFileManager");
    if (fm) {
        VBHookInst(fm, "containerURLForSecurityApplicationGroupIdentifier:",
                   (IMP)VBAppGroupURL);
    }

    // E2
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
int vb_version(void) { return 0x050000; }

@implementation VidoraBypassLoader

+ (void)load {
    // 立即安装；vb_install 也保留，供外部/CI 引用
    @autoreleasepool {
        VBInstallAll();
    }
}

@end
