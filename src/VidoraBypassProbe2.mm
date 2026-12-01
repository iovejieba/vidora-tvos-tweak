//
//  VidoraBypassMem.mm — 运行时磁盘可写性探针
//
//  ═══════════════════════════════════════════════════════════════════════
//  为什么要这样做
//  ═══════════════════════════════════════════════════════════════════════
//    FF（内存库）→ 正常启动 ✅   dylib 没问题
//    EE（磁盘库）→ 秒退无 ips     磁盘路径死锁/卡住
//
//    tvOS 无越狱：看不到 NSLog、读不到沙盒文件。
//    唯一信息源是 .ips。
//
//    而不闪退的 App 不会产生 .ips。
//
//  ⇒ 所以：**用内存库保证启动，启动 4 秒后测磁盘，
//          测完主动崩一次，把结果编码进崩溃地址。**
//
//    这样既绕开磁盘死锁，又能拿到可信的诊断数据。
//
//  ═══════════════════════════════════════════════════════════════════════
//  编码（0xAABB06xx）
//  ═══════════════════════════════════════════════════════════════════════
//    0xAABB0601  Documents 根目录写文件失败
//    0xAABB0602  Documents/Library/Application Support 建目录或写失败
//    0xAABB0603  在 AppSupport 下创建 .sqlite 文件失败
//    0xAABB0604  文件能建但写入内容失败（磁盘满/只读挂载）
//    0xAABB0605  group container（hook 后的 Documents）不可写
//    0xAABB0606  临时目录 NSTemporaryDirectory 不可写
//    0xAABB0600  以上全部成功 ⇒ 沙盒可写，问题在 SwiftData/SQLite 本身
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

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
// E 层（不建目录，交给 App；这里只返回 Documents）
// ---------------------------------------------------------------------------
static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *docs = [[fm URLsForDirectory:NSDocumentDirectory
                             inDomains:NSUserDomainMask] lastObject];
    return docs ?: [fm temporaryDirectory];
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

// ===========================================================================
// 运行时磁盘可写性测试（App 跑起来之后执行）
// ===========================================================================
static void VBRuntimeDiskTest(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;

    NSURL *docs = [[fm URLsForDirectory:NSDocumentDirectory
                             inDomains:NSUserDomainMask] lastObject];
    if (!docs) VBCrash(0xAABB0601ULL);

    // --- 1. Documents 根目录 ---
    NSString *p1 = [docs.path stringByAppendingPathComponent:@"vbt1.txt"];
    if (![@"x" writeToFile:p1 atomically:YES
                  encoding:NSUTF8StringEncoding error:&err]) {
        VBCrash(0xAABB0601ULL);
    }
    [fm removeItemAtPath:p1 error:NULL];

    // --- 2. Library/Application Support ---
    NSURL *sup = [docs URLByAppendingPathComponent:@"Library/Application Support"
                                       isDirectory:YES];
    if (![fm createDirectoryAtURL:sup withIntermediateDirectories:YES
                       attributes:nil error:&err]) {
        VBCrash(0xAABB0602ULL);
    }
    NSString *p2 = [sup.path stringByAppendingPathComponent:@"vbt2.txt"];
    if (![@"x" writeToFile:p2 atomically:YES
                  encoding:NSUTF8StringEncoding error:&err]) {
        VBCrash(0xAABB0602ULL);
    }
    [fm removeItemAtPath:p2 error:NULL];

    // --- 3. 建 .sqlite 文件 ---
    NSString *sq = [sup.path stringByAppendingPathComponent:@"vbt.sqlite"];
    if (![fm createFileAtPath:sq contents:[NSData data] attributes:nil]) {
        VBCrash(0xAABB0603ULL);
    }

    // --- 4. 真写内容（模拟 SQLite 页写入）---
    NSData *blob = [NSMutableData dataWithLength:4096];
    if (![blob writeToFile:sq atomically:YES]) {
        VBCrash(0xAABB0604ULL);
    }
    // 再追加写，模拟 WAL
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:sq];
    if (!fh) VBCrash(0xAABB0604ULL);
    @try {
        [fh seekToEndOfFile];
        [fh writeData:blob];
        [fh synchronizeFile];
        [fh closeFile];
    } @catch (NSException *e) {
        VBCrash(0xAABB0604ULL);
    }
    [fm removeItemAtPath:sq error:NULL];

    // --- 5. group container（走我们的 hook）---
    NSURL *grp = [fm containerURLForSecurityApplicationGroupIdentifier:
                  @"group.date.wwmm.vidora"];
    if (!grp) VBCrash(0xAABB0605ULL);
    NSString *p5 = [grp.path stringByAppendingPathComponent:@"vbt5.txt"];
    if (![@"x" writeToFile:p5 atomically:YES
                  encoding:NSUTF8StringEncoding error:&err]) {
        VBCrash(0xAABB0605ULL);
    }
    [fm removeItemAtPath:p5 error:NULL];

    // --- 6. 临时目录 ---
    NSString *tmp = NSTemporaryDirectory();
    if (!tmp) VBCrash(0xAABB0606ULL);
    NSString *p6 = [tmp stringByAppendingPathComponent:@"vbt6.txt"];
    if (![@"x" writeToFile:p6 atomically:YES
                  encoding:NSUTF8StringEncoding error:&err]) {
        VBCrash(0xAABB0606ULL);
    }
    [fm removeItemAtPath:p6 error:NULL];

    // --- 全部通过 ---
    VBCrash(0xAABB0600ULL);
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
int vb_version(void) { return 0x0D0000; }

@implementation VidoraBypassLoader

+ (void)load {
    @autoreleasepool {
        VBInstallAll();

        // 关键：+load 里不碰文件系统（沙盒未挂载）。
        // 等 App 真正跑起来 4 秒后，在主队列测磁盘。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            VBRuntimeDiskTest();
        });
    }
}

@end
