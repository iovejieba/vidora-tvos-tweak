//
//  VidoraBypass.mm — Vidora (tvOS) 侧载补丁
//
//  ═══════════════════════════════════════════════════════════════════════
//  版本 3：诊断优先
//  ═══════════════════════════════════════════════════════════════════════
//
//  tvOS 无越狱 → 拿不到 NSLog、读不到沙盒文件。唯一信息源是 .ips。
//
//  所以诊断结果通过 **崩溃地址** 回传：
//    Swift/ObjC 里访问一个精心构造的非法地址，ips 会记录
//        "subtype": "KERN_INVALID_ADDRESS at 0x... -> ..."
//    地址的末几位就是诊断结果，直接可读。
//
//  地址编码（低 16 位 = 检测项编号，次 8 位 = 结果）：
//        0xAABB_CCDD
//        CC = 检测项
//        DD = 结果（1=是 0=否）
//
//  检测项：
//        01  Documents 可写
//        02  Library/Application Support 可写
//        03  group container 非 nil
//        04  group container 可写
//        05  能否创建 .store 文件
//
//  这样一次侧载就能拿到全部答案，不用再猜。
// ═══════════════════════════════════════════════════════════════════════

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

#define LOG(fmt, ...) NSLog(@"[VidoraBypass] " fmt, ##__VA_ARGS__)

// ===========================================================================
// 崩溃地址回传
// ===========================================================================

static void VBDiagCrash(NSString *reason) {
    // 用 fixed 地址触发 SIGSEGV，让 ips 的 faulting address 携带信息
    volatile uint64_t *p = (volatile uint64_t *)0xAABBCC00ULL;
    *p = 1;
    (void)reason;
}

// ===========================================================================
// 钩子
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

// E. App Group -> Documents
// SenPlayer 实测：必须返回 Documents，不是 tmp
static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    if (![groupID isKindOfClass:[NSString class]] || groupID.length == 0) return nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *u = [[fm URLsForDirectory:NSDocumentDirectory
                          inDomains:NSUserDomainMask] lastObject];
    return u ?: [fm temporaryDirectory];
}

// E2. initWithSuiteName: group.* -> standardUserDefaults
typedef id (*VBInitSuiteFn)(id, SEL, NSString *);
static VBInitSuiteFn g_origInitSuite = NULL;

static id VBInitWithSuiteName(id self, SEL _cmd, NSString *suite) {
    if ([suite isKindOfClass:[NSString class]] && [suite hasPrefix:@"group."]) {
        return [NSUserDefaults standardUserDefaults];
    }
    if (g_origInitSuite) return g_origInitSuite(self, _cmd, suite);
    return [NSUserDefaults standardUserDefaults];
}

// ===========================================================================
// 安装
// ===========================================================================

static void VBInstallAll(void) {
    Class fm = objc_getClass("NSFileManager");
    if (fm) VBHookInst(fm, "containerURLForSecurityApplicationGroupIdentifier:",
                       (IMP)VBAppGroupURL);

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

// ===========================================================================
// 诊断：结果通过崩溃地址编码回传
// ===========================================================================

static void VBDiagnose(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;

    // --- 01: Documents 可写 ---
    NSURL *docs = [[fm URLsForDirectory:NSDocumentDirectory
                              inDomains:NSUserDomainMask] lastObject];
    BOOL docsOK = NO;
    if (docs) {
        NSString *t = [docs.path stringByAppendingPathComponent:@".vbt"];
        docsOK = [@"x" writeToFile:t atomically:YES
                          encoding:NSUTF8StringEncoding error:NULL];
        if (docsOK) [fm removeItemAtPath:t error:NULL];
    }

    // --- 02: Application Support 可写 ---
    NSURL *asup = [[fm URLsForDirectory:NSApplicationSupportDirectory
                              inDomains:NSUserDomainMask] lastObject];
    BOOL asupOK = NO;
    if (asup) {
        [fm createDirectoryAtURL:asup withIntermediateDirectories:YES
                      attributes:nil error:&err];
        NSString *t = [asup.path stringByAppendingPathComponent:@".vbt"];
        asupOK = [@"x" writeToFile:t atomically:YES
                          encoding:NSUTF8StringEncoding error:NULL];
        if (asupOK) [fm removeItemAtPath:t error:NULL];
    }

    // --- 03/04: group container ---
    // 注意：我们的 hook 已把 group 变成 Documents，所以这里必定非 nil
    NSURL *grp = [fm containerURLForSecurityApplicationGroupIdentifier:
                  @"group.date.wwmm.vidora"];
    BOOL grpOK = (grp != nil);
    BOOL grpWrite = NO;
    if (grpOK) {
        [fm createDirectoryAtURL:grp withIntermediateDirectories:YES
                      attributes:nil error:&err];
        NSString *t = [grp.path stringByAppendingPathComponent:@".vbt"];
        grpWrite = [@"x" writeToFile:t atomically:YES
                           encoding:NSUTF8StringEncoding error:NULL];
        if (grpWrite) [fm removeItemAtPath:t error:NULL];
    }

    // --- 05: 能否在 Documents 建 Vidora.store ---
    BOOL storeOK = NO;
    if (docs) {
        NSString *sp = [docs.path stringByAppendingPathComponent:@"Vidora.store"];
        storeOK = [fm createFileAtPath:sp contents:[NSData data] attributes:nil];
    }

    // 全部通过 → 不崩，正常继续
    if (docsOK && asupOK && grpOK && grpWrite && storeOK) {
        LOG(@"diag all OK");
        return;
    }

    // 有失败 → 用崩溃地址回传（一次只报第一个失败项，便于定位）
    uint64_t addr = 0xAABBCC00ULL;
    if (!docsOK)      addr |= 0x0100;
    else if (!asupOK) addr |= 0x0200;
    else if (!grpOK)  addr |= 0x0300;
    else if (!grpWrite) addr |= 0x0400;
    else if (!storeOK)  addr |= 0x0500;

    volatile uint64_t *p = (volatile uint64_t *)addr;
    *p = 1;
}

// ===========================================================================
// 入口
// ===========================================================================

@interface VidoraBypassLoader : NSObject
@end

// 导出符号（CI 的 verify_dylib.py 会检查）
int vb_install(void) {
    @autoreleasepool { VBInstallAll(); }
    return 0;
}
int vb_version(void) { return 0x020000; }

@implementation VidoraBypassLoader

+ (void)load {
    @autoreleasepool {
        VBInstallAll();
        VBDiagnose();
    }
}

@end
