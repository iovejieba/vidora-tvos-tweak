//
//  VidoraBypassProbe2.mm — 复刻 II 的机制，只换测试内容
//
//  ═══════════════════════════════════════════════════════════════════════
//  血泪教训：探针机制必须和「已验证能出 ips」的版本完全一致
//  ═══════════════════════════════════════════════════════════════════════
//    II  主队列 10s + writeToFile:atomically:YES      → ✅ 出 ips (0xAABB0814)
//    LL  主队列 10s + 4种写入方式                     → ❌ 无 ips
//    MM  **后台队列** 5s + 同上                        → ❌ 无 ips
//    NN  **后台队列** 3s + 什么都不测，纯崩            → ❌ 无 ips
//
//  ⇒ 后台队列投递崩溃拿不到 ips。
//  ⇒ 本版：**主队列 + 10 秒**，与 II 完全一致，
//          只把测试函数体换成 4 种写入方式。
//
//  ═══════════════════════════════════════════════════════════════════════
//  编码 0xAABB09xy（与 II 的读法一致）
//  ═══════════════════════════════════════════════════════════════════════
//    x = Documents 方式位图
//    y = Caches    方式位图
//
//    bit0  原子写 atomically:YES 成功
//    bit1  直接写 atomically:NO  成功
//    bit2  NSData 写成功
//    bit3  POSIX open/write 成功
//
//  对照 II 的 0xAABB0814（Caches/tmp 可写，Doc/Lib/Home/AppSupport 不可写）：
//    若 Documents 的 x=0F → II 的结论错了（很可能原子写是唯一问题）
//    若 Documents 的 x=00 → II 的结论成立
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <fcntl.h>
#include <unistd.h>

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

// ---- E 层：与 II 完全一致（返回 Documents）----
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
// 四种写入方式
// ===========================================================================
static uint8_t VBWriteModes(NSString *dir) {
    if (![dir isKindOfClass:[NSString class]] || dir.length == 0) return 0;

    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) return 0;

    uint8_t mask = 0;

    // 1) 原子写
    NSString *p1 = [dir stringByAppendingPathComponent:@"vba.txt"];
    if ([@"x" writeToFile:p1 atomically:YES encoding:NSUTF8StringEncoding error:NULL])
        mask |= 1u << 0;
    [fm removeItemAtPath:p1 error:NULL];

    // 2) 直接写
    NSString *p2 = [dir stringByAppendingPathComponent:@"vbb.txt"];
    if ([@"x" writeToFile:p2 atomically:NO encoding:NSUTF8StringEncoding error:NULL])
        mask |= 1u << 1;
    [fm removeItemAtPath:p2 error:NULL];

    // 3) NSData 直接写
    NSString *p3 = [dir stringByAppendingPathComponent:@"vbc.bin"];
    NSData *d = [NSData dataWithBytes:"x" length:1];
    if ([d writeToFile:p3 atomically:NO]) mask |= 1u << 2;
    [fm removeItemAtPath:p3 error:NULL];

    // 4) POSIX
    NSString *p4 = [dir stringByAppendingPathComponent:@"vbd.txt"];
    const char *cp = [p4 fileSystemRepresentation];
    int fd = open(cp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) {
        ssize_t n = write(fd, "x", 1);
        close(fd);
        if (n == 1) mask |= 1u << 3;
        unlink(cp);
    }

    return mask;
}

static void VBRuntimeMatrix(void) {
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                          NSUserDomainMask, YES) lastObject];
    NSString *caches = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory,
                                                            NSUserDomainMask, YES) lastObject];

    uint8_t x = VBWriteModes(docs);
    uint8_t y = VBWriteModes(caches);

    VBCrash(0xAABB0900ULL | ((uint64_t)(x & 0x0F) << 4) | (uint64_t)(y & 0x0F));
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
int vb_version(void) { return 0x150000; }

@implementation VidoraBypassLoader

+ (void)load {
    @autoreleasepool {
        VBInstallAll();

        // 与 II 完全一致：主队列 + 10 秒
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            VBRuntimeMatrix();
        });
    }
}

@end
