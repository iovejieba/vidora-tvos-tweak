//
//  VidoraBypassMem.mm — 全路径可写性矩阵（位掩码版）
//
//  ═══════════════════════════════════════════════════════════════════════
//  上一版的错误
//  ═══════════════════════════════════════════════════════════════════════
//    按顺序测、遇第一个失败就崩 ⇒ 一次只能知道「最靠前的那个不行」，
//    后面的路径测都没测。要拿全矩阵得跑 8 次，纯浪费。
//
//  ═══════════════════════════════════════════════════════════════════════
//  本版：位掩码，一次拿全
//  ═══════════════════════════════════════════════════════════════════════
//    地址固定 0xAABB0800，低 8 位是结果位图：
//
//      bit0  NSDocumentDirectory        可写
//      bit1  NSLibraryDirectory         可写
//      bit2  NSCachesDirectory          可写
//      bit3  NSApplicationSupportDirectory 可写
//      bit4  NSTemporaryDirectory       可写
//      bit5  NSHomeDirectory            可写
//      bit6  group container（走 hook）  可写
//      bit7  系统真实 group container 非 nil
//
//    读法示例：
//      0xAABB08FF → 全可写（最理想）
//      0xAABB08E0 → 只有临时目录/Home/group 可用
//      0xAABB0860 → 只有 Home + group
//      0xAABB0800 → 全不可写
//
//    崩溃地址在 ips 的 exception.subtype 里直接可读，不用换算。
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

static IMP g_realAppGroupIMP = NULL;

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
    BOOL ok = [@"x" writeToFile:probe atomically:YES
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
    method_setImplementation(m, g_realAppGroupIMP);       // 临时还原
    id r = ((id (*)(id, SEL, NSString *))g_realAppGroupIMP)([fm defaultManager], sel, gid);
    method_setImplementation(m, cur);                      // 装回
    return r;
}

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
int vb_version(void) { return 0x0F0000; }

@implementation VidoraBypassLoader

+ (void)load {
    @autoreleasepool {
        VBInstallAll();

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            VBRuntimePathMatrix();
        });
    }
}

@end
