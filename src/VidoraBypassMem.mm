//
//  VidoraBypassMem.mm — 五层 + 延迟磁盘探测
//
//  ═══════════════════════════════════════════════════════════════════════
//  背景
//  ═══════════════════════════════════════════════════════════════════════
//    Y 包（四容器内存库 + 五层 hook + 跳过同步）→ 启动成功、会员生效
//    Z 包（还原磁盘库，其余一致）        → 闪退，且**没有生成 ips**
//
//  "没有 ips" 常见于主线程被 watchdog 杀掉（黑屏 ~20s 后自退），
//  也可能崩在极早期。
//
//  ═══════════════════════════════════════════════════════════════════════
//  本包要回答的问题
//  ═══════════════════════════════════════════════════════════════════════
//    「App 跑起来之后再写磁盘，是否能成功？」
//      · 能 → 说明失败是「时机过早」，可以做延迟持久化
//      · 不能 → 磁盘路径确实不可用，内存是唯一解
//
//  做法：容器仍用内存库（保证能启动），
//        启动 3 秒后在主队列做磁盘写入测试，结果用崩溃地址回传：
//
//      0xAABB0101  写 Documents 失败
//      0xAABB0102  Library/Application Support 建/写失败
//      0xAABB0103  建 Vidora.store 失败
//      （都不崩 = 全部成功，App 继续运行）
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static void VBCrash(uint64_t code) {
    volatile uint64_t *p = (volatile uint64_t *)code;
    *p = 1;
}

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
// E2 层：initWithSuiteName:（+1 引用契约）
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
// 延迟磁盘探测：App 跑起来之后再做
// ===========================================================================

static void VBPostLaunchDiskTest(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;

    NSURL *docs = [[fm URLsForDirectory:NSDocumentDirectory
                             inDomains:NSUserDomainMask] lastObject];
    if (!docs) VBCrash(0xAABB0101ULL);

    // 1) Documents 直接写
    NSString *t1 = [docs.path stringByAppendingPathComponent:@"vbprobe.doc"];
    if (![@"x" writeToFile:t1 atomically:YES
                  encoding:NSUTF8StringEncoding error:&err]) {
        VBCrash(0xAABB0101ULL);
    }
    [fm removeItemAtPath:t1 error:NULL];

    // 2) Library/Application Support 建目录 + 写
    NSURL *support = [docs URLByAppendingPathComponent:@"Library/Application Support"
                                           isDirectory:YES];
    if (![fm createDirectoryAtURL:support withIntermediateDirectories:YES
                       attributes:nil error:&err]) {
        VBCrash(0xAABB0102ULL);
    }
    NSString *t2 = [support.path stringByAppendingPathComponent:@"vbprobe.supp"];
    if (![@"x" writeToFile:t2 atomically:YES
                  encoding:NSUTF8StringEncoding error:&err]) {
        VBCrash(0xAABB0102ULL);
    }
    [fm removeItemAtPath:t2 error:NULL];

    // 3) 在 support 下建一个 .store 命名文件（模拟 SwiftData）
    NSString *store = [support.path stringByAppendingPathComponent:@"Vidora.store"];
    if (![fm createFileAtPath:store contents:[NSData data] attributes:nil]) {
        VBCrash(0xAABB0103ULL);
    }
    [fm removeItemAtPath:store error:NULL];

    // 全部成功 → 不崩，App 继续跑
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
int vb_version(void) { return 0x070000; }

@implementation VidoraBypassLoader

+ (void)load {
    @autoreleasepool {
        VBInstallAll();

        // App 跑起来 3 秒后测磁盘：模拟「进入程序后再持久化」
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            VBPostLaunchDiskTest();
        });
    }
}

@end
