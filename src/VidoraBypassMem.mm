//
//  VidoraBypassMem.mm — 五层 + 卡死看门狗
//
//  ═══════════════════════════════════════════════════════════════════════
//  已确认
//  ═══════════════════════════════════════════════════════════════════════
//    BB（内存库 + E 层修复）→ 启动正常 ✅
//    CC（磁盘库 + E 层修复）→ 闪退且**没有 ips** ⇒ 主线程卡死被系统杀掉
//
//  Z（磁盘库，无 E 修复）现象相同。
//
//  ⇒ 磁盘模式下卡死的位置还没定位到。
//
//  ═══════════════════════════════════════════════════════════════════════
//  本版：看门狗
//  ═══════════════════════════════════════════════════════════════════════
//    后台线程 sleep 6 秒；如果主线程仍未进入 runloop（用原子标志判断），
//    就主动崩，用崩溃地址报告「卡在哪一步」。
//
//    崩溃地址编码（0xAABB02xx）：
//      0xAABB0200  卡死在 sub_100047AF4（建 Library/Application Support）
//      0xAABB0201  建目录调用次数 > 0 但全部失败
//      0xAABB0202  建目录成功，卡在后续（SwiftData 写 store）
//      0xAABB0203  根本没走到建目录
//
//  同时 hook createDirectoryAtURL: 记录调用与结果。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static void VBCrash(uint64_t code) {
    volatile uint64_t *p = (volatile uint64_t *)code;
    *p = 1;
}

// ---------------------------------------------------------------------------
// 状态记录（无锁，够用）
// ---------------------------------------------------------------------------
static volatile int g_createCalls   = 0;   // createDirectory 调用次数
static volatile int g_createOK      = 0;   // 成功次数
static volatile int g_createFail    = 0;   // 失败次数
static volatile int g_mainLoopAlive = 0;   // 主线程是否已跑起来
static volatile int g_groupCalls    = 0;   // app group 查询次数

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
// hook: createDirectoryAtURL:withIntermediateDirectories:attributes:error:
// ---------------------------------------------------------------------------
typedef BOOL (*VBCreateDirFn)(id, SEL, NSURL *, BOOL, NSDictionary *, NSError **);
static VBCreateDirFn g_origCreateDir = NULL;

static BOOL VBCreateDir(id self, SEL _cmd, NSURL *url, BOOL intermediate,
                        NSDictionary *attrs, NSError **err) {
    g_createCalls++;
    BOOL r = g_origCreateDir ? g_origCreateDir(self, _cmd, url, intermediate, attrs, err) : NO;
    if (r) g_createOK++; else g_createFail++;
    return r;
}

// ---------------------------------------------------------------------------
// E 层：App Group -> Documents（每次确保目录）
// ---------------------------------------------------------------------------
static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    g_groupCalls++;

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
// E2 层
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
// 安装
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

        SEL cd = sel_registerName("createDirectoryAtURL:withIntermediateDirectories:attributes:error:");
        Method m = class_getInstanceMethod(fm, cd);
        if (m) {
            g_origCreateDir = (VBCreateDirFn)method_getImplementation(m);
            method_setImplementation(m, (IMP)VBCreateDir);
        }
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
int vb_version(void) { return 0x090000; }

@implementation VidoraBypassLoader

+ (void)load {
    @autoreleasepool {
        VBInstallAll();
        (void)VBAppGroupURL(nil, nil, @"group.date.wwmm.vidora");

        // 主队列标记：能跑到这里说明 runloop 活了
        dispatch_async(dispatch_get_main_queue(), ^{
            g_mainLoopAlive = 1;
        });

        // 看门狗：6 秒后仍卡在启动阶段 → 崩，报告卡点
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            if (g_mainLoopAlive) return;          // 正常启动，不打扰

            uint64_t code = 0xAABB0200ULL;
            if (g_createCalls == 0) {
                code = 0xAABB0203ULL;             // 没走到建目录
            } else if (g_createFail > 0 && g_createOK == 0) {
                code = 0xAABB0201ULL;             // 全失败
            } else if (g_createOK > 0) {
                code = 0xAABB0202ULL;             // 建成功但仍卡住
            }
            VBCrash(code);
        });
    }
}

@end
