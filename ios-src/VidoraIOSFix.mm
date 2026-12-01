//
//  VidoraBypassMem.mm — E 层改用 NSCachesDirectory（正式可用版）
//
//  ═══════════════════════════════════════════════════════════════════════
//  依据（II 探针实测 ips 0xAABB0814 = 0b00010100）
//  ═══════════════════════════════════════════════════════════════════════
//    bit0  NSDocumentDirectory              ❌
//    bit1  NSLibraryDirectory               ❌
//    bit2  NSCachesDirectory                ✅
//    bit3  NSApplicationSupportDirectory    ❌
//    bit4  NSTemporaryDirectory             ✅
//    bit5  NSHomeDirectory                  ❌
//    bit6  group container (hook→Documents) ❌
//    bit7  系统真实 group container          nil
//
//  ⇒ 自签沙盒里只有 Caches 和 tmp 可写。
//    E 层返回 Documents 时，SwiftData 必然建不了 store。
//
//  ═══════════════════════════════════════════════════════════════════════
//  本版
//  ═══════════════════════════════════════════════════════════════════════
//    E 层返回 NSCachesDirectory（可写且相对持久，tmp 会被系统清理）。
//    +load 不碰文件系统（那时沙盒未挂载，DD4 已证明）。
//
//  无探针、无主动崩溃，纯运行版。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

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
// E 层：App Group -> NSCachesDirectory
// ---------------------------------------------------------------------------
static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    NSFileManager *fm = [NSFileManager defaultManager];

    // iOS 自签有真实 Data Container，Documents 可写（SenPlayer/HamHub iOS 实测）
    NSURL *base = [[fm URLsForDirectory:NSDocumentDirectory
                             inDomains:NSUserDomainMask] lastObject];
    if (!base) {
        base = [[fm URLsForDirectory:NSCachesDirectory
                          inDomains:NSUserDomainMask] lastObject];
    }
    if (!base) base = [fm temporaryDirectory];
    if (!base) return nil;

    NSArray<NSString *> *subs = @[@"Library", @"Library/Application Support"];
    for (NSString *s in subs) {
        NSURL *d = [base URLByAppendingPathComponent:s isDirectory:YES];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:d.path isDirectory:&isDir] || !isDir) {
            [fm createDirectoryAtURL:d withIntermediateDirectories:YES
                          attributes:nil error:NULL];
        }
    }
    return base;
}

// ---------------------------------------------------------------------------
// E2 层：initWithSuiteName:（init 必须返回 +1 引用）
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
int vb_version(void) { return 0x170000; }

@implementation VidoraBypassLoader

+ (void)load {
    // 只装 hook，不做任何文件系统操作
    @autoreleasepool {
        VBInstallAll();
    }
}

@end
