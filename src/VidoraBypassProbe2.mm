//
//  VidoraBypassProbe2.mm — 后台线程写入方式探针
//
//  ═══════════════════════════════════════════════════════════════════════
//  上一版问题
//  ═══════════════════════════════════════════════════════════════════════
//    LL 包：App 启动正常，10 秒后结束，但**没有 ips**。
//
//    原因推断：测试跑在**主线程**（dispatch_after → main queue）。
//    writeToFile 在不可写目录上可能长时间阻塞（权限检查/超时重试），
//    主线程被 watchdog 杀掉（~20s），这种情况不写 ips。
//
//  ═══════════════════════════════════════════════════════════════════════
//  本版
//  ═══════════════════════════════════════════════════════════════════════
//    1. 测试放**后台全局队列**，绝不阻塞主线程
//    2. 后台线程崩溃会产生正常 ips（faulting thread 是后台线程）
//    3. 每个写入操作都加超时保护（用简单先验判断，避免卡住）
//
//  地址格式不变：0xAABB09xy
//    x = Documents 方式位图（bit0 原子 / bit1 直接 / bit2 NSData / bit3 POSIX）
//    y = Caches    方式位图（同上）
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

static id VBNilCK0(id self, SEL _cmd) { return nil; }
static id VBNilCK1(id self, SEL _cmd, id a) { return nil; }
static id VBNilPF2(id self, SEL _cmd, id a, id b) { return nil; }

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
// 四种写入方式（每个都先做一次 access() 预检，避免卡死）
// ===========================================================================
static uint8_t VBTestWrites(NSString *dir) {
    if (![dir isKindOfClass:[NSString class]] || dir.length == 0) return 0;

    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dir isDirectory:&isDir] || !isDir) return 0;

    // 预检：目录是否可写（W_OK），不可写就别试了，避免阻塞
    const char *dp = [dir fileSystemRepresentation];
    BOOL accessW = (access(dp, W_OK) == 0);

    uint8_t mask = 0;

    // 1) 原子写
    if (accessW) {
        NSString *p1 = [dir stringByAppendingPathComponent:@"vba.txt"];
        if ([@"x" writeToFile:p1 atomically:YES
                    encoding:NSUTF8StringEncoding error:NULL])
            mask |= 1u << 0;
        [fm removeItemAtPath:p1 error:NULL];
    }

    // 2) 直接写
    if (accessW) {
        NSString *p2 = [dir stringByAppendingPathComponent:@"vbb.txt"];
        if ([@"x" writeToFile:p2 atomically:NO
                    encoding:NSUTF8StringEncoding error:NULL])
            mask |= 1u << 1;
        [fm removeItemAtPath:p2 error:NULL];
    }

    // 3) NSData 直接写
    if (accessW) {
        NSString *p3 = [dir stringByAppendingPathComponent:@"vbc.bin"];
        NSData *d = [NSData dataWithBytes:"x" length:1];
        if ([d writeToFile:p3 atomically:NO]) mask |= 1u << 2;
        [fm removeItemAtPath:p3 error:NULL];
    }

    // 4) POSIX
    {
        NSString *p4 = [dir stringByAppendingPathComponent:@"vbd.txt"];
        const char *cp = [p4 fileSystemRepresentation];
        int fd = open(cp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd >= 0) {
            ssize_t n = write(fd, "x", 1);
            close(fd);
            if (n == 1) mask |= 1u << 3;
            unlink(cp);
        }
    }

    // access(W_OK) 的结果单独编码进 bit4，帮助区分「权限拒绝」和「写入失败」
    if (accessW) mask |= 1u << 4;

    return mask;
}

static void VBRuntimeWriteMatrix(void) {
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,
                                                          NSUserDomainMask, YES) lastObject];
    NSString *caches = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory,
                                                           NSUserDomainMask, YES) lastObject];

    uint8_t docMask = VBTestWrites(docs);   // 低 5 位有效
    uint8_t cchMask = VBTestWrites(caches);

    // 只用低 5 位，避免溢出到高半字节
    uint64_t code = 0xAABB0900ULL
                  | ((uint64_t)(docMask & 0x1F) << 8)
                  | (uint64_t)(cchMask & 0x1F);
    VBCrash(code);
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
int vb_version(void) { return 0x120000; }

@implementation VidoraBypassLoader

+ (void)load {
    @autoreleasepool {
        VBInstallAll();

        // 5 秒后切到**后台队列**测试 —— 绝不阻塞主线程
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                VBRuntimeWriteMatrix();
            }
        });
    }
}

@end
