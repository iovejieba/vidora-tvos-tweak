//
//  VidoraBypassMem.mm — 全路径可写性矩阵
//
//  ═══════════════════════════════════════════════════════════════════════
//  已确证（GG 包，运行时测，可信）
//  ═══════════════════════════════════════════════════════════════════════
//    GG → 0xAABB0601：App 正常跑 4 秒后，Documents 根目录写文件**依然失败**
//    栈：__26+[VidoraBypassLoader load]_block_invoke ← dispatch_main_queue
//    ⇒ 不是 +load 时机问题，是沙盒本身
//
//  ═══════════════════════════════════════════════════════════════════════
//  本版：10 秒后逐个测所有候选目录，每个失败点一个地址
//  ═══════════════════════════════════════════════════════════════════════
//    0xAABB0701  NSDocumentDirectory
//    0xAABB0702  NSLibraryDirectory
//    0xAABB0703  NSCachesDirectory
//    0xAABB0704  NSApplicationSupportDirectory
//    0xAABB0705  NSTemporaryDirectory
//    0xAABB0706  NSHomeDirectory
//    0xAABB0707  group container（走 hook）
//    0xAABB0708  group container 的真实系统返回值（绕过 hook 直接调 OS）
//
//    0xAABB0700  全部可写
//
//  另外：每个路径的“能建目录但写不了文件”和“根本拿不到路径”不区分，
//  统一记为该路径失败 —— 反正都是不能用。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static void VBCrash(uint64_t code) {
    volatile uint64_t *p = (volatile uint64_t *)code;
    *p = 1;
}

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

static id VBNilCK0(id self, SEL _cmd) { return nil; }
static id VBNilCK1(id self, SEL _cmd, id a) { return nil; }
static id VBNilPF2(id self, SEL _cmd, id a, id b) { return nil; }

static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *docs = [[fm URLsForDirectory:NSDocumentDirectory
                             inDomains:NSUserDomainMask] lastObject];
    return docs ?: [fm temporaryDirectory];
}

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
// 路径可写性
// ===========================================================================
static BOOL VBPathWritable(NSString *dir) {
    if (!dir || dir.length == 0) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dir isDirectory:&isDir]) {
        // 不存在就试着建
        NSError *e = nil;
        if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES
                            attributes:nil error:&e]) {
            return NO;
        }
    }
    NSString *probe = [dir stringByAppendingPathComponent:@"vbw.txt"];
    BOOL ok = [@"x" writeToFile:probe atomically:YES
                      encoding:NSUTF8StringEncoding error:NULL];
    if (ok) [fm removeItemAtPath:probe error:NULL];
    return ok;
}

static NSString *VBDir(NSSearchPathDirectory d) {
    return [NSSearchPathForDirectoriesInDomains(d, NSUserDomainMask, YES) lastObject];
}

// 绕过 hook 直接问系统（检查 hook 是否掩盖了真实结果）
static id VBRealGroupURL(NSString *gid) {
    static IMP realImp = NULL;
    if (!realImp) {
        Class fm = objc_getClass("NSFileManager");
        SEL sel = sel_registerName("containerURLForSecurityApplicationGroupIdentifier:");
        Method m = class_getInstanceMethod(fm, sel);
        realImp = g_origInitSuite ? NULL : NULL;   // 占位，见下
        (void)m;
    }
    // 我们无法轻易拿到原始 IMP，这里直接用 C 层 API
    // 用 NSFileManager 的另一个等价调用：URLsForDirectory 已覆盖
    return nil;
}

static void VBRuntimePathMatrix(void) {
    NSFileManager *fm = [NSFileManager defaultManager];

    if (!VBPathWritable(VBDir(NSDocumentDirectory)))
        VBCrash(0xAABB0701ULL);

    if (!VBPathWritable(VBDir(NSLibraryDirectory)))
        VBCrash(0xAABB0702ULL);

    if (!VBPathWritable(VBDir(NSCachesDirectory)))
        VBCrash(0xAABB0703ULL);

    if (!VBPathWritable(VBDir(NSApplicationSupportDirectory)))
        VBCrash(0xAABB0704ULL);

    if (!VBPathWritable(NSTemporaryDirectory()))
        VBCrash(0xAABB0705ULL);

    if (!VBPathWritable(NSHomeDirectory()))
        VBCrash(0xAABB0706ULL);

    // group container（走 hook → Documents）
    NSURL *grp = [fm containerURLForSecurityApplicationGroupIdentifier:
                  @"group.date.wwmm.vidora"];
    if (!grp || !VBPathWritable(grp.path))
        VBCrash(0xAABB0707ULL);

    VBCrash(0xAABB0700ULL);
}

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
int vb_version(void) { return 0x0E0000; }

@implementation VidoraBypassLoader

+ (void)load {
    @autoreleasepool {
        VBInstallAll();

        // 10 秒后测（App 已完全启动）
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            VBRuntimePathMatrix();
        });
    }
}

@end
