//
//  VidoraBypassProbe2.mm — II 的逐字节复刻，只改一个参数
//
//  ═══════════════════════════════════════════════════════════════════════
//  探针稳定性对照
//  ═══════════════════════════════════════════════════════════════════════
//    II  主队列10s + VBPathWritable(atomically:YES)  → ✅ 出 ips 0xAABB0814
//    OO  主队列10s + 4种方式(含 POSIX open)          → ❌ 无 ips
//    MM  后台队列5s  + 4种方式                        → ❌ 无 ips
//    NN  后台队列3s  + 纯崩                           → ❌ 无 ips
//
//  ⇒ 怀疑 POSIX open() 在受限目录上阻塞主线程，App 被 watchdog 杀掉。
//
//  ═══════════════════════════════════════════════════════════════════════
//  本版：II 的逐字节复刻，仅把 atomically 从 YES 改成 NO
//  ═══════════════════════════════════════════════════════════════════════
//  这是唯一的变量差异。
//
//  结果解读（地址 0xAABB08xx，与 II 同格式）：
//    II   = 0xAABB0814  (Documents 失败)
//    本版 = ?
//      若 0xAABB08FF → 全部可写 ⇒ 原子写的 rename 是唯一障碍！
//      若 0xAABB08xx 与 II 相同 → Documents 真的不可写
//
//  没有 POSIX、没有 NSData、没有后台队列。只有 writeToFile + atomically 的值变了。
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

static IMP g_realAppGroupIMP = NULL;

static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *docs = [[fm URLsForDirectory:NSDocumentDirectory
                             inDomains:NSUserDomainMask] lastObject];
    return docs ?: [fm temporaryDirectory];
}

static id VBNilCK0(id self, SEL _cmd) { return nil; }
static id VBNilCK1(id self, SEL _cmd, id a) { return nil; }
static id VBNilPF2(id self, SEL _cmd, id a, id b) { return nil; }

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
// 与 II 完全相同的 VBPathWritable，**唯一差异：atomically:NO**
// ===========================================================================
static BOOL VBPathWritable(NSString *dir) {
    if (![dir isKindOfClass:[NSString class]] || dir.length == 0) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) {
        if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES
                            attributes:nil error:NULL]) {
            return NO;
        }
    }
    NSString *probe = [dir stringByAppendingPathComponent:@"vbw.txt"];
    BOOL ok = [@"x" writeToFile:probe atomically:NO      // ← 只改这一处
                      encoding:NSUTF8StringEncoding error:NULL];
    if (ok) [fm removeItemAtPath:probe error:NULL];
    return ok;
}

static NSString *VBDir(NSSearchPathDirectory d) {
    return [NSSearchPathForDirectoriesInDomains(d, NSUserDomainMask, YES) lastObject];
}

static id VBRealGroupURL(NSString *gid) {
    Class fm = objc_getClass("NSFileManager");
    if (!fm || !g_realAppGroupIMP) return nil;
    SEL sel = sel_registerName("containerURLForSecurityApplicationGroupIdentifier:");
    Method m = class_getInstanceMethod(fm, sel);
    if (!m) return nil;
    IMP cur = method_getImplementation(m);
    method_setImplementation(m, g_realAppGroupIMP);
    id r = ((id (*)(id, SEL, NSString *))g_realAppGroupIMP)([fm defaultManager], sel, gid);
    method_setImplementation(m, cur);
    return r;
}

// 与 II 完全相同的矩阵函数，编码格式一致
static void VBRuntimePathMatrix(void) {
    uint64_t bits = 0;

    if (VBPathWritable(VBDir(NSDocumentDirectory)))            bits |= (1u << 0);
    if (VBPathWritable(VBDir(NSLibraryDirectory)))             bits |= (1u << 1);
    if (VBPathWritable(VBDir(NSCachesDirectory)))              bits |= (1u << 2);
    if (VBPathWritable(VBDir(NSApplicationSupportDirectory)))  bits |= (1u << 3);
    if (VBPathWritable(NSTemporaryDirectory()))                bits |= (1u << 4);
    if (VBPathWritable(NSHomeDirectory()))                     bits |= (1u << 5);

    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *grp = [fm containerURLForSecurityApplicationGroupIdentifier:
                  @"group.date.wwmm.vidora"];
    if (grp && VBPathWritable(grp.path))                        bits |= (1u << 6);

    id real = VBRealGroupURL(@"group.date.wwmm.vidora");
    if (real != nil)                                           bits |= (1u << 7);

    VBCrash(0xAABB0800ULL | bits);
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
        SEL gsel = sel_registerName("containerURLForSecurityApplicationGroupIdentifier:");
        Method gm = class_getInstanceMethod(fm, gsel);
        if (gm) {
            g_realAppGroupIMP = method_getImplementation(gm);
            method_setImplementation(gm, (IMP)VBAppGroupURL);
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
int vb_version(void) { return 0x160000; }

@implementation VidoraBypassLoader

+ (void)load {
    @autoreleasepool {
        VBInstallAll();

        // 与 II 完全一致：主队列 + 10 秒
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            VBRuntimePathMatrix();
        });
    }
}

@end
