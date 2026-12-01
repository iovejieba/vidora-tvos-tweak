//
//  VidoraBypassMem.mm — 同步分点探针
//
//  ═══════════════════════════════════════════════════════════════════════
//  事实
//  ═══════════════════════════════════════════════════════════════════════
//    BB（内存库 + E 修复）→ 正常启动 ✅
//    CC（磁盘库 + E 修复）→ **点开秒闪退，无 ips**
//
//  秒退 = 极早期崩溃，尚未走到能产生 ips 的阶段。
//  看门狗（6 秒）来不及，必须改成**同步崩溃**：在关键节点立刻崩，
//  立即就能拿到 ips。
//
//  ═══════════════════════════════════════════════════════════════════════
//  探针点（每次只启用一个，值为 STAGE）
//  ═══════════════════════════════════════════════════════════════════════
//    STAGE 1  进入 +load，装好 hook 后立刻崩
//    STAGE 2  E 层第一次被调用时崩
//    STAGE 3  createDirectoryAtURL 第一次被调用时崩
//    STAGE 4  createDirectoryAtURL 返回后崩（看结果）
//    STAGE 0  不崩（正常运行，用于确认基线）
//
//  编译期用 -DVB_STAGE=n 选择。默认 0。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#ifndef VB_STAGE
#define VB_STAGE 0
#endif

static void VBCrash(uint64_t code) {
    volatile uint64_t *p = (volatile uint64_t *)code;
    *p = 1;
}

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
// createDirectoryAtURL hook
// ---------------------------------------------------------------------------
typedef BOOL (*VBCreateDirFn)(id, SEL, NSURL *, BOOL, NSDictionary *, NSError **);
static VBCreateDirFn g_origCreateDir = NULL;

static BOOL VBCreateDir(id self, SEL _cmd, NSURL *url, BOOL intermediate,
                        NSDictionary *attrs, NSError **err) {
#if VB_STAGE == 3
    VBCrash(0xAABB0303ULL);          // 一进来就崩
#endif
    BOOL r = g_origCreateDir ? g_origCreateDir(self, _cmd, url, intermediate, attrs, err) : NO;
#if VB_STAGE == 4
    // 成功 → 0xAABB0401；失败 → 0xAABB0402
    VBCrash(r ? 0xAABB0401ULL : 0xAABB0402ULL);
#endif
    return r;
}

// ---------------------------------------------------------------------------
// E 层
// ---------------------------------------------------------------------------
static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
#if VB_STAGE == 2
    VBCrash(0xAABB0302ULL);
#endif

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
int vb_version(void) { return 0x0A0000 + VB_STAGE; }

@implementation VidoraBypassLoader

+ (void)load {
    @autoreleasepool {
        VBInstallAll();

#if VB_STAGE == 1
        VBCrash(0xAABB0301ULL);      // hook 装好就崩，验证 +load 本身没问题
#endif

        (void)VBAppGroupURL(nil, nil, @"group.date.wwmm.vidora");
    }
}

@end
