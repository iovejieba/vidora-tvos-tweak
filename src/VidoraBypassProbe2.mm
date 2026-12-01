//
//  VidoraBypassMem.mm — 五层（去掉 +load 的文件系统操作）
//
//  ═══════════════════════════════════════════════════════════════════════
//  DD4 探针结论（ips 实测）
//  ═══════════════════════════════════════════════════════════════════════
//    崩溃地址 0xAABB0402 ⇒ createDirectoryAtURL **失败**
//    调用栈：
//        VBCreateDir
//        VBAppGroupURL
//        +[VidoraBypassLoader load]      ← 我自己在 +load 里主动调的
//        dyld4::prepare
//
//    ⇒ +load 跑在 dyld 初始化阶段，**沙盒还没挂载**，
//      此时任何文件系统写入都失败。
//
//    ⇒ 证实：磁盘失败是「时机」问题，不是权限/路径问题。
//
//  ═══════════════════════════════════════════════════════════════════════
//  本版修复
//  ═══════════════════════════════════════════════════════════════════════
//    1. +load 里**不做任何文件系统操作**，只装 hook
//    2. 目录创建完全交给 App 自己调用 E 层时触发（那时沙盒已就绪）
//    3. 预建目录的逻辑保留在 E 层内部，每次调用都检查
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

// ---------------------------------------------------------------------------
// 钩子工具
// ---------------------------------------------------------------------------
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

// ---------------------------------------------------------------------------
// B/C/D 层
// ---------------------------------------------------------------------------
static id VBNilCK0(id self, SEL _cmd) { return nil; }
static id VBNilCK1(id self, SEL _cmd, id a) { return nil; }
static id VBNilPF2(id self, SEL _cmd, id a, id b) { return nil; }

// ---------------------------------------------------------------------------
// E 层：App Group -> Documents
//
// 目录创建在 App 调用时进行（沙盒已就绪）。
// 每次都检查，幂等。
// ---------------------------------------------------------------------------
static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    NSFileManager *fm = [NSFileManager defaultManager];

    NSURL *docs = [[fm URLsForDirectory:NSDocumentDirectory
                             inDomains:NSUserDomainMask] lastObject];
    if (!docs) docs = [fm temporaryDirectory];
    if (!docs) return nil;

    NSArray<NSString *> *subs = @[@"Library", @"Library/Application Support",
                                  @"Library/Caches"];
    for (NSString *s in subs) {
        NSURL *d = [docs URLByAppendingPathComponent:s isDirectory:YES];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:d.path isDirectory:&isDir] || !isDir) {
            [fm createDirectoryAtURL:d withIntermediateDirectories:YES
                          attributes:nil error:NULL];
        }
    }
    return docs;
}

// ---------------------------------------------------------------------------
// E2 层（+1 引用契约）
// ---------------------------------------------------------------------------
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

// ---------------------------------------------------------------------------
// 安装（只装 hook，不碰文件系统）
// ---------------------------------------------------------------------------
static void VBInstallAll(void) {
    Class ck = objc_getClass("CKContainer");
    if (ck) {
        VBHookClass(ck, "defaultContainer", (IMP)VBNilCK0);
        VBHookClass(ck, "containerWithIdentifier:", (IMP)VBNilCK1);
    }
    Class pf = objc_getClass("PFCloudKitContainerProvider");
    if (pf) VBHookInst(pf, "containerWithIdentifier:options:", (IMP)VBNilPF2);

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
int vb_version(void) { return 0x0B0000; }

@implementation VidoraBypassLoader

+ (void)load {
    // 只装 hook。**不做任何文件系统操作** —— +load 阶段沙盒未挂载。
    @autoreleasepool {
        VBInstallAll();
    }
}

@end
