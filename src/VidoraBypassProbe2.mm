//
//  VidoraBypassProbe2.mm — 写入方式细分探针
//
//  ═══════════════════════════════════════════════════════════════════════
//  为什么要细分
//  ═══════════════════════════════════════════════════════════════════════
//    上一位掩码探针结果 0xAABB0814：
//        Caches YES / tmp YES
//        Documents NO / Library NO / Home NO / AppSupport NO
//
//    但 SenPlayer 用 Documents 正常 ⇒ 矛盾。
//
//    怀疑：探针用了 writeToFile:atomically:YES，
//          原子写需要「同目录写临时文件 + rename」，
//          如果 rename 被拒，原子写失败，但直接写可能成功。
//
//  ═══════════════════════════════════════════════════════════════════════
//  本版：每个目录用 4 种方式各测一遍
//  ═══════════════════════════════════════════════════════════════════════
//    方式 1  writeToFile:atomically:YES   （原子，需 rename）
//    方式 2  writeToFile:atomically:NO    （直接写）
//    方式 3  NSData writeToFile:atomically:NO
//    方式 4  POSIX open/write/close
//
//  输出：两个崩溃地址连续写，用一次崩溃表达两段信息
//
//  地址设计：0xAABB09 | (方式位图 << 8) | 目录位图
//    · 低 8 位  = 目录可写位图（任一方式成功即置位）
//    · 高 8 位  = 哪些方式整体可用
//
//  一次崩溃即可：
//    例 0xAABB090F  → 低8位 0x0F：前4个目录（Doc/Lib/Cache/AppSupport）可写
//                    高8位 0x00：无额外信息
//
//  为了精确，改成：先只测 Documents 的 4 种方式，结果放低 4 位，
//  再用第二位输出 Caches 的 4 种方式。这样能直接对比。
//
//  ⇒ 地址 0xAABB09xy
//      x = Documents 方式位图（bit0 原子 / bit1 直接 / bit2 NSData / bit3 POSIX）
//      y = Caches    方式位图（同上）
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdio.h>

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
    NSURL *caches = [[fm URLsForDirectory:NSCachesDirectory
                               inDomains:NSUserDomainMask] lastObject];
    return caches ?: [fm temporaryDirectory];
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
// 四种写入方式
// ===========================================================================
static uint8_t VBTestWrites(NSString *dir) {
    if (![dir isKindOfClass:[NSString class]] || dir.length == 0) return 0;

    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) return 0;

    uint8_t mask = 0;

    // 1) 原子写（写 tmp + rename）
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

    // 4) POSIX open/write/close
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

static void VBRuntimeWriteMatrix(void) {
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                          NSUserDomainMask, YES) lastObject];
    NSString *caches = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory,
                                                            NSUserDomainMask, YES) lastObject];

    uint8_t docMask = VBTestWrites(docs);
    uint8_t cchMask = VBTestWrites(caches);

    VBCrash(0xAABB0900ULL | ((uint64_t)docMask << 4) | cchMask);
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
int vb_version(void) { return 0x110000; }

@implementation VidoraBypassLoader

+ (void)load {
    @autoreleasepool {
        VBInstallAll();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            VBRuntimeWriteMatrix();
        });
    }
}

@end
